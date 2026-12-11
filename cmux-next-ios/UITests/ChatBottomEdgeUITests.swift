import XCTest

/// I25 (stress rig, 2026-12-04, iPhone 17 Pro and 16e): read up a chat waiting on an approval, and
/// the approval panel sat 44 pt above the screen's bottom with the transcript's rows drawn sharp in
/// the strip under it, so the panel looked like it floated over the chat. At the newest row the
/// strip is empty and the same panel looks flush. The composer rests in the same place and showed
/// the same rows under it.
///
/// Every state reads the strip between the bottom stack and the home indicator in a screenshot:
/// the share of its pixels drawn as ink (far from the page's own color). The rows under the stack
/// fade into the page there, as they do under the clock at the top and under the terminal's
/// composer (the bottom scroll edge).
///
/// Run: `cmux-next-ios-sim.sh test ui=ChatBottomEdgeUITests video`.
final class ChatBottomEdgeUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    override func tearDown() { XCUIDevice.shared.appearance = .light }

    /// The approval panel in a workspace tab, at the newest row and read up the transcript, then
    /// the composer that replaces it once answered, read up again.
    @MainActor func testApprovalPanelSitsOnTheBottomLight() { approval("light") }
    @MainActor func testApprovalPanelSitsOnTheBottomDark() { approval("dark") }

    /// The composer of the agent chat pushed over the Chief tab and of the agent tab, read up the transcript.
    @MainActor func testComposerSitsOnTheBottomLight() { composer("light") }
    @MainActor func testComposerSitsOnTheBottomDark() { composer("dark") }

    /// At most this share of the strip's pixels may be ink. Rows drawn sharp there cover several
    /// percent of it (a line of text crosses the strip on almost every screen read up a chat).
    static let inkLimit = 0.004

    // MARK: Scenarios

    @MainActor
    private func approval(_ look: String) {
        let app = launch(look, arguments: ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                           "-devswitch.stress.mockAgents", "on"],
                         environment: ["CMUX_MOBILE_STRESS_MOCK": "500", "CMUX_MOBILE_STRESS_MOCK_RATE": "8"])
        defer { app.terminate() }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 40), "the Workspaces list\n\(app.debugDescription)")
        // A row asking permission opens on its approval (the I25 rig's chat).
        let asking = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "is asking permission")).firstMatch
        XCTAssertTrue(asking.waitForExistence(timeout: 90), "a waiting row\n\(app.debugDescription)")
        var tries = 0
        while !asking.isHittable, tries < 6 {
            list.swipeDown()
            tries += 1
        }
        asking.tap()
        let allow = app.buttons["Allow once"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 30), "the chat's approval\n\(app.debugDescription)")
        pause(1.5)
        let panel = app.buttons["Reply instead"].firstMatch
        judge(app, "\(look) approval at the newest row", stack: panel)
        readUp(app, 1)
        judge(app, "\(look) approval read up 1", stack: panel)
        readUp(app, 3)
        judge(app, "\(look) approval read up 4", stack: panel)

        // Answered: the composer takes the panel's place.
        let jump = app.buttons["Jump to bottom"].firstMatch
        if jump.waitForExistence(timeout: 3), jump.isHittable { jump.tap() }
        pause(1.5)
        if allow.waitForExistence(timeout: 5), allow.isHittable { allow.tap() }
        pause(2)
        readUp(app, 2)
        judge(app, "\(look) tab composer read up 2", stack: composerElement(app))
    }

    @MainActor
    private func composer(_ look: String) {
        for (surface, demo) in [("agent chat", "kbd-chat"), ("agent tab", "kbd-tab")] {
            let app = launch(look, arguments: ["-cmux-mobile-demo", demo], environment: [:])
            let stack = composerElement(app)
            XCTAssertTrue(stack.waitForExistence(timeout: 30), "\(surface): the composer\n\(app.debugDescription)")
            pause(1.5)
            judge(app, "\(look) \(surface) composer at the newest row", stack: stack)
            readUp(app, 2)
            judge(app, "\(look) \(surface) composer read up 2", stack: stack)
            app.terminate()
        }
    }

    // MARK: The strip

    /// The strip between the bottom stack and the home indicator, read in a screenshot.
    @MainActor
    private func judge(_ app: XCUIApplication, _ name: String, stack: XCUIElement) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let screen = app.frame
        // Under the stack (its lowest element, plus the panel's own padding), and clear of the
        // home indicator (about 13 pt from the bottom).
        let stackBottom = stack.exists ? stack.frame.maxY + 14 : screen.maxY - 40
        let top = max(stackBottom, screen.maxY - 40)
        let strip = CGRect(x: screen.minX + 16, y: top, width: screen.width - 32, height: screen.maxY - 15 - top)
        guard strip.height >= 8 else {
            XCTFail("\(name): no strip under the stack (stack bottom \(stackBottom) of \(screen.maxY))")
            return
        }
        guard let ink = try? Self.ink(shot.image, in: strip) else {
            XCTFail("\(name): the screenshot could not be read")
            return
        }
        let line = String(format: "%@: ink %.4f of the strip y %.0f-%.0f (stack bottom %.0f, screen %.0f), page luma %.0f, darkest-lightest %.0f",
                          name, ink.share, strip.minY, strip.maxY, stackBottom, screen.maxY, ink.page, ink.spread)
        let numbers = XCTAttachment(string: line)
        numbers.name = "\(name) numbers"
        numbers.lifetime = .keepAlways
        add(numbers)
        XCTContext.runActivity(named: line) { _ in }
        XCTAssertLessThanOrEqual(ink.share, Self.inkLimit, "\(name): rows drawn under the bottom stack: \(line)")
    }

    /// The share of `rect`'s pixels (points) whose Rec. 709 luma is more than 64 of 255 from the
    /// strip's median (the page), the median itself, and the strip's luma range.
    private static func ink(_ image: UIImage, in rect: CGRect) throws -> (share: Double, page: Double, spread: Double) {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        let crop = try XCTUnwrap(cg.cropping(to: pixels))
        let width = crop.width, height = crop.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw CocoaError(.featureUnsupported) }
        var lumas: [Double] = []
        lumas.reserveCapacity(width * height)
        for index in stride(from: 0, to: data.count, by: 4) {
            lumas.append(0.2126 * Double(data[index]) + 0.7152 * Double(data[index + 1]) + 0.0722 * Double(data[index + 2]))
        }
        let sorted = lumas.sorted()
        let page = sorted[sorted.count / 2]
        let inked = lumas.filter { abs($0 - page) > 64 }.count
        return (Double(inked) / Double(max(lumas.count, 1)), page, (sorted.last ?? 0) - (sorted.first ?? 0))
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ look: String, arguments: [String], environment: [String: String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", look] + arguments
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// The composer's lowest element: its field, or the collapsed composer.
    @MainActor
    private func composerElement(_ app: XCUIApplication) -> XCUIElement {
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        return collapsed.exists ? collapsed : app.textViews["chat.composer.field"].firstMatch
    }

    /// Older rows: `screens` drags down the transcript, each about a third of the screen, clear of
    /// the stack and the header.
    @MainActor
    private func readUp(_ app: XCUIApplication, _ screens: Int) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        for _ in 0..<screens {
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 300)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        pause(1.5)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }
}
