import XCTest

/// The tab grid's More has no New submenu: the (+) at the bottom left of the same screen already
/// offers New Agent Chat, New Terminal and New Browser Tab (Aziz, 2026-12-19: "i'd even argue having
/// a new button here is redundant since we already have a button bottom left"). His screenshot also
/// showed More › New › New Agent Chat with no icon beside it, while New Terminal and New Browser Tab
/// had theirs. So every New Agent Chat row this test opens must draw an icon too: the (+) menu's
/// rows, and the New Workspace panel's.
///
/// An icon is checked in pixels: the row's leading strip, before its title, must hold ink that
/// stands off the row's own background (`inkPixels`). Each menu's frame is kept as an attachment,
/// in light and dark.
///
///     ios-live test --ref SHA test ui=GridMoreNoNewUITests
final class GridMoreNoNewUITests: XCTestCase {
    /// What More must not list: the New submenu, a single New Tab row, or any (+) option.
    static let newTitles = ["New", "New Tab", "New Agent Chat", "New Terminal", "New Browser Tab"]
    /// The (+) menu's three kinds on the mock Mac.
    static let plusTitles = ["New Agent Chat", "New Terminal", "New Browser Tab"]
    /// The fewest ink pixels that make an icon (a 15 pt symbol at 3x covers well over a thousand).
    static let minInk = 80

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testMoreHasNoNewLight() { moreHasNoNew("light") }
    @MainActor func testMoreHasNoNewDark() { moreHasNoNew("dark") }
    @MainActor func testPlusOffersEveryKindWithIconLight() { plusOffersEveryKindWithIcon("light") }
    @MainActor func testPlusOffersEveryKindWithIconDark() { plusOffersEveryKindWithIcon("dark") }
    @MainActor func testComposeNewAgentChatHasIconLight() { composeNewAgentChatHasIcon("light") }
    @MainActor func testComposeNewAgentChatHasIconDark() { composeNewAgentChatHasIcon("dark") }

    // MARK: The checks

    /// More opens with the workspace's rows and no New entry of any kind.
    @MainActor
    private func moreHasNoNew(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        openGrid(app)
        app.buttons["tabs.overview.more"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Close All Tabs"].firstMatch.waitForExistence(timeout: 5), "More's menu (\(look))\n\(app.debugDescription)")
        pause(1.2)
        shot(app, "more-\(look)")
        let byID = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.menu.workspace.newTab'"))
        XCTAssertEqual(byID.count, 0, "More lists no New row (\(look))\n\(app.debugDescription)")
        let byTitle = app.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != 'tabs.overview.new'", Self.newTitles))
        XCTAssertEqual(byTitle.count, 0, "More lists none of \(Self.newTitles) (\(look)): \(byTitle.allElementsBoundByIndex.map(\.label))")
        // Still the workspace's own menu: Select Tabs and its rows are there.
        XCTAssertTrue(app.buttons["Select Tabs"].firstMatch.exists, "More keeps Select Tabs (\(look))")
    }

    /// (+) still lists all three kinds, each with an icon before its title.
    @MainActor
    private func plusOffersEveryKindWithIcon(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        openGrid(app)
        app.descendants(matching: .any)["tabs.overview.new"].firstMatch.tap()
        XCTAssertTrue(row(app, "New Agent Chat").waitForExistence(timeout: 5), "(+) opens its menu (\(look))\n\(app.debugDescription)")
        pause(1.2)
        shot(app, "plus-\(look)")
        let screen = app.screenshot()
        for title in Self.plusTitles {
            let element = row(app, title)
            XCTAssertTrue(element.exists, "(+) lists \(title) (\(look))\n\(app.debugDescription)")
            guard element.exists else { continue }
            let ink = Self.inkPixels(screen, row: element)
            XCTAssertGreaterThanOrEqual(ink, Self.minInk, "(+) › \(title) draws an icon (\(look)): \(ink) ink pixels before its title")
        }
    }

    /// The Workspaces list's New Workspace panel: its New Agent Chat row draws its icon.
    @MainActor
    private func composeNewAgentChatHasIcon(_ look: String) {
        let app = launch(look, ["-cmux-mobile-reset-folder-access", "-cmux-mobile-agent-chats"])
        defer { app.terminate() }
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace (\(look))\n\(app.debugDescription)")
        // This branch's New Workspace is a menu with a primary action: a tap starts a workspace, a
        // hold opens the menu with New Agent Chat in it.
        new.press(forDuration: 1.0)
        let chat = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Agent Chat'")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 5), "the panel lists New Agent Chat (\(look))\n\(app.debugDescription)")
        pause(1.2)
        shot(app, "compose-\(look)")
        let ink = Self.inkPixels(app.screenshot(), row: chat)
        XCTAssertGreaterThanOrEqual(ink, Self.minInk, "the panel's New Agent Chat draws an icon (\(look)): \(ink) ink pixels before its title")
    }

    // MARK: Driving the app

    @MainActor
    private func launch(_ look: String, _ arguments: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.horizontalTabs", "<false/>", "-cmuxMobile.settings.appearance", look,
                                "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light"] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func openGrid(_ app: XCUIApplication) {
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the strip workspace's row\n\(app.debugDescription)")
        row.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 20), "the workspace's page\n\(app.debugDescription)")
        pause(1.0)
        tabs.tap()
        XCTAssertTrue(app.buttons["tabs.overview.more"].waitForExistence(timeout: 10), "the grid\n\(app.debugDescription)")
        pause(1.0)
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] %@ AND identifier != 'tabs.overview.new'", title)).firstMatch
    }

    // MARK: Pixels

    /// Pixels in the row's leading strip, before its title, that stand well off the strip's own
    /// background (its median brightness): the icon's ink. A row with no icon has none but noise.
    @MainActor
    static func inkPixels(_ screen: XCUIScreenshot, row: XCUIElement) -> Int {
        let image = screen.image
        guard let cg = image.cgImage else { return 0 }
        let scale = image.scale
        let frame = row.frame
        let text = row.staticTexts.firstMatch
        // Up to the title, else the leading 22 % (a menu row's icon column).
        var end = frame.minX + frame.width * 0.22
        if text.exists, text.frame.minX > frame.minX + 8, text.frame.minX < frame.midX { end = text.frame.minX - 3 }
        let strip = CGRect(x: frame.minX, y: frame.minY + frame.height * 0.15, width: max(0, end - frame.minX), height: frame.height * 0.7)
        let pixels = CGRect(x: strip.minX * scale, y: strip.minY * scale, width: strip.width * scale, height: strip.height * scale).integral
        guard let crop = cg.cropping(to: pixels) else { return 0 }
        let w = crop.width, h = crop.height
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return 0 }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        var lum = [Double](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            lum[i] = (0.2126 * Double(bytes[i * 4]) + 0.7152 * Double(bytes[i * 4 + 1]) + 0.0722 * Double(bytes[i * 4 + 2])) / 255
        }
        let median = lum.sorted()[lum.count / 2]
        return lum.filter { abs($0 - median) > 0.3 }.count
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "grid-more-no-new-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
