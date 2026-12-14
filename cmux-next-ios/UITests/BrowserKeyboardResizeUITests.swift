import XCTest

/// I30, Aziz on a real iPhone 16 Plus: "a weird momentary resize occurs when the keyboard comes
/// up. that shouldn't happen. the streamed height alone should change, not the width", "the
/// navigation < > buttons should be aligned with the show keyboard button" and "the bar pinned
/// to the keyboard after it shows is too ugly, redesign it."
///
/// The page is `-cmux-mobile-browser-events resize`: the real browser tab, model and decoder
/// over a synthetic Mac that renders a web page at each size the phone asks for, 400 ms late
/// as a Mac is. Its picture has magenta bars down both side edges, a navy header at its top
/// and a green band at its bottom, so a screenshot says where the picture is drawn.
///
/// Before the fix, every keyboard show drew the old picture fitted into the shortened page:
/// its magenta edges stood about 90 pt in from each side for the Mac's latency.
///
/// Then, on the cmux INTERNAL build with the horizontal tabs (the default): "The < > navigation
/// buttons moved to the top ... keep them in the bottom bar, aligned with the omnibar" and "the
/// show-keyboard button is hidden under the omnibar ... It must sit to the right of the
/// omnibar, all on one row". The bottom row is the old bottom bar's `[‹ ›] [address] [⌨]`.
final class BrowserKeyboardResizeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testKeyboardChangesOnlyTheStreamedHeightLight() throws {
        try keyboardChangesOnlyTheStreamedHeight(.light)
    }

    @MainActor
    func testKeyboardChangesOnlyTheStreamedHeightDark() throws {
        try keyboardChangesOnlyTheStreamedHeight(.dark)
    }

    /// The horizontal tabs with the bottom thumb row (`shell.toolbarPlacement` bottom, the
    /// release default): the same one row at the bottom, no second ‹ › anywhere.
    @MainActor
    func testKeyboardWithTheBottomThumbRow() throws {
        try keyboardChangesOnlyTheStreamedHeight(.dark, placement: "bottom")
    }

    /// Settings › Horizontal tabs off: the top bar is the address bar, the ‹ › are TabsKit's
    /// Thumb Dock (at the bottom with the thumb row), and the page's own Keyboard button sits on
    /// the dock's line.
    @MainActor
    func testKeyboardWithoutHorizontalTabs() throws {
        try keyboardChangesOnlyTheStreamedHeight(.light, horizontalTabs: false, placement: "bottom")
    }

    /// The row's page menu (the old capsule's leading glyph) opens the page's menu, grown up out
    /// of the address capsule, and a tap outside closes it.
    @MainActor
    func testPageMenuGrowsUpFromTheRow() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let app = launch(style: nil)
            _ = try waitForPicture(app)
            let address = app.descendants(matching: .any)["browser.bottomSearch"]
            XCTAssertTrue(address.waitForExistence(timeout: 10), "the bottom address\n\(app.debugDescription)")
            tap(app.buttons["browser.pageMenu"])
            let copy = app.buttons["Copy Link"]
            XCTAssertTrue(copy.waitForExistence(timeout: 5), "the page menu did not open\n\(app.debugDescription)")
            pause(0.6)
            attach(XCUIScreen.main.screenshot(), "menu-\(Self.name(appearance))")
            // A system menu anchored to the ≡: its rows sit above the row, never over it, near
            // the capsule's leading edge.
            XCTAssertLessThanOrEqual(copy.frame.maxY, address.frame.minY + 1, "the menu covers the row")
            XCTAssertLessThanOrEqual(abs(copy.frame.minX - address.frame.minX), 40, "the menu is not by its button")
            XCTAssertGreaterThanOrEqual(copy.frame.minX, 7.5, "the menu runs off the screen")
            XCTAssertLessThanOrEqual(copy.frame.maxX, app.frame.width - 7.5, "the menu runs off the screen")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.2)).tap()
            XCTAssertTrue(copy.waitForNonExistence(timeout: 5), "the page menu did not close")
            app.terminate()
        }
    }

    /// Each key bar variant (`browser.keybar`) in light and dark, for the design review; the
    /// shipped one is `groups`. Its layout is checked as the shipped one's is.
    @MainActor
    func testKeyBarVariants() throws {
        for style in ["groups", "capsule", "caps"] {
            for appearance in [XCUIDevice.Appearance.light, .dark] {
                XCUIDevice.shared.appearance = appearance
                let app = launch(style: style)
                let page = try waitForPicture(app)
                let inset = app.buttons["Page Back"].waitForExistence(timeout: 10) ? app.buttons["Page Back"].frame.minX : 34
                tap(app.buttons["browser.keyboard"])
                let done = app.buttons["browser.key.done"]
                XCTAssertTrue(done.waitForExistence(timeout: 10), "\(style): Hide Keyboard\n\(app.debugDescription)")
                dismissKeyboardTip(app)
                pause(1.2)
                attach(XCUIScreen.main.screenshot(), "bar-\(style)-\(Self.name(appearance))")
                checkBar(app, page: page, style: style, dockInset: inset)
                app.terminate()
            }
        }
    }

    @MainActor
    private func keyboardChangesOnlyTheStreamedHeight(_ appearance: XCUIDevice.Appearance, horizontalTabs: Bool = true,
                                                      placement: String = "top") throws {
        XCUIDevice.shared.appearance = appearance
        let mode = Self.name(appearance) + (horizontalTabs ? "" : "-address-bar") + (placement == "top" ? "" : "-\(placement)")
        let app = launch(style: nil, horizontalTabs: horizontalTabs, placement: placement)
        let page = try waitForPicture(app)
        pause(0.8)
        let screen = XCUIScreen.main.screenshot()
        attach(screen, "\(mode)-1-before")
        // Where the picture starts: under the top bar (the stream view itself spans the screen
        // with the horizontal tabs). Every frame through show and hide keeps its header there.
        guard let top = Pixels(screen).headerTop(x: page.width / 2, from: page.minY) else {
            XCTFail("no navy header on the page before the keyboard")
            return
        }

        // The Keyboard button on the ‹ › line: same center line, size and inset.
        let keyboard = app.buttons["browser.keyboard"]
        let back = app.buttons["Page Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), "the page's ‹ ›\n\(app.debugDescription)")
        let dock = back.frame.union(app.buttons["Page Forward"].frame)
        let width = page.width
        // ‹ › stay at the bottom (they had moved to the page's top left).
        XCTAssertGreaterThan(dock.minY, page.midY, "‹ › are not in the bottom row")
        if horizontalTabs {
            checkRow(app, dock: dock, width: width)
            // The page ends above the row, as it ended above the old bottom bar: none of it under the glass.
            if let bottom = Pixels(screen).greenBand(x: width / 2, from: top) {
                XCTAssertLessThanOrEqual(bottom, dock.minY - 7, "the page runs under the bottom row")
            } else {
                XCTFail("no bottom edge of the picture found")
            }
        }
        XCTAssertEqual(keyboard.frame.midY, dock.midY, accuracy: 0.5, "the Keyboard button is off the dock's center line")
        XCTAssertEqual(keyboard.frame.height, dock.height, accuracy: 0.5, "the Keyboard button is not the dock's height")
        XCTAssertEqual(keyboard.frame.width, keyboard.frame.height, accuracy: 0.5, "the Keyboard button is not a circle")
        XCTAssertEqual(width - keyboard.frame.maxX, dock.minX, accuracy: 0.5, "the Keyboard button is not at the dock's inset")
        let keyboardCenterX = keyboard.frame.midX

        // Show: every frame through the keyboard's rise and the Mac's answer.
        tap(keyboard)
        let shown = burst(seconds: 1.6)
        // Attached first: a failing frame stays in the result.
        attachEvery(shown, "\(mode)-2-show")
        check(shown, page: page, top: top, label: "\(mode) show")
        dismissKeyboardTip(app)
        pause(0.6)
        attach(XCUIScreen.main.screenshot(), "\(mode)-3-keyboard-up")

        // The bar: Hide Keyboard under where the Keyboard button sat, the keys on its line,
        // the first one at the dock's inset, all above the keyboard's keys.
        let done = app.buttons["browser.key.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Hide Keyboard\n\(app.debugDescription)")
        XCTAssertEqual(done.frame.midX, keyboardCenterX, accuracy: 0.5, "Hide Keyboard is not under the Keyboard button")
        checkBar(app, page: page, style: "groups", dockInset: dock.minX)

        // The Mac's shorter picture: still the full width, its bottom above the bar.
        let up = Pixels(XCUIScreen.main.screenshot())
        if let bottom = up.greenBand(x: width / 2, from: page.minY) {
            XCTAssertLessThanOrEqual(bottom, done.frame.minY + 1, "the shortened page reaches under the key bar")
        } else {
            XCTFail("no bottom edge of the shortened picture found")
        }

        // Hide: the same, the other way.
        tap(done)
        let hidden = burst(seconds: 1.6)
        attachEvery(hidden, "\(mode)-4-hide")
        check(hidden, page: page, top: top, label: "\(mode) hide")
        pause(0.6)
        attach(XCUIScreen.main.screenshot(), "\(mode)-5-after")
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "the Keyboard button came back")
        XCTAssertEqual(keyboard.frame.midY, dock.midY, accuracy: 0.5, "the Keyboard button came back off the dock's line")
    }

    // MARK: Checks

    /// The horizontal tabs' bottom row: `[‹ ›] [address] [⌨]`, the old bottom bar's 48 pt row,
    /// 34 pt in from the sides with 8 pt gaps, one center line; the address between the two,
    /// never under the Keyboard button.
    @MainActor
    private func checkRow(_ app: XCUIApplication, dock: CGRect, width: CGFloat) {
        let address = app.descendants(matching: .any)["browser.bottomSearch"]
        let keyboard = app.buttons["browser.keyboard"].frame
        XCTAssertTrue(address.waitForExistence(timeout: 5), "the bottom address\n\(app.debugDescription)")
        let field = address.frame
        XCTAssertEqual(dock.minX, 34, accuracy: 0.5, "‹ › are not at the old bar's side inset")
        XCTAssertEqual(dock.width, 88, accuracy: 0.5, "‹ › are not the old bar's back | forward capsule")
        XCTAssertEqual(dock.height, 48, accuracy: 0.5, "‹ › are not 48 pt tall")
        XCTAssertEqual(field.height, 48, accuracy: 0.5, "the address is not 48 pt tall")
        XCTAssertEqual(field.midY, dock.midY, accuracy: 0.5, "the address is off ‹ ›'s line")
        XCTAssertEqual(keyboard.midY, field.midY, accuracy: 0.5, "Keyboard is off the address's line")
        XCTAssertEqual(field.minX - dock.maxX, 8, accuracy: 0.5, "the gap after ‹ › is not 8 pt")
        XCTAssertEqual(keyboard.minX - field.maxX, 8, accuracy: 0.5, "the address runs under Keyboard")
        XCTAssertEqual(width - keyboard.maxX, 34, accuracy: 0.5, "Keyboard is not at the old bar's side inset")
        // One ‹ › on screen: the row's (the kit's dock had shown a second one under Back).
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Page Back'")).count, 1, "a second ‹ › is on screen")
        // The old capsule's ends: the page menu leading (48 pt slot), reload trailing (44 pt slot).
        let menu = app.buttons["browser.pageMenu"]
        let reload = app.buttons["browser.reload"]
        XCTAssertTrue(menu.exists && reload.exists, "the address capsule has no page menu or reload\n\(app.debugDescription)")
        XCTAssertEqual(menu.frame.minX, field.minX, accuracy: 0.5, "the page menu is not at the capsule's leading end")
        XCTAssertEqual(menu.frame.width, 48, accuracy: 0.5, "the page menu slot is not the old 48 pt")
        XCTAssertEqual(reload.frame.maxX, field.maxX, accuracy: 0.5, "reload is not at the capsule's trailing end")
        XCTAssertEqual(reload.frame.width, 44, accuracy: 0.5, "the reload slot is not the old 44 pt")
        XCTAssertEqual(menu.frame.midY, field.midY, accuracy: 0.5, "the page menu is off the row's line")
        XCTAssertEqual(reload.frame.midY, field.midY, accuracy: 0.5, "reload is off the row's line")
    }

    /// In every frame the picture spans the page's full width (its magenta edges at the
    /// screen's edges) and starts where it started before the keyboard, `top` (its navy header there).
    @MainActor
    private func check(_ shots: [XCUIScreenshot], page: CGRect, top: CGFloat, label: String) {
        XCTAssertGreaterThan(shots.count, 4, "\(label): too few frames sampled")
        let probe = top + 120
        for (index, shot) in shots.enumerated() {
            let pixels = Pixels(shot)
            guard let edges = pixels.magentaEdges(y: probe) else {
                attach(shot, "\(label)-frame-\(index)-no-picture")
                XCTFail("\(label) frame \(index): no picture edge on the probe row (the picture moved or shrank)")
                return
            }
            if edges.left > 1.5 || edges.right < page.width - 1.5 {
                attach(shot, "\(label)-frame-\(index)-narrow")
                XCTFail("\(label) frame \(index): the picture spans \(edges.left)...\(edges.right) pt of \(page.width): its width changed")
                return
            }
            if !pixels.isHeader(x: page.width / 2, y: top + 8) {
                attach(shot, "\(label)-frame-\(index)-moved")
                XCTFail("\(label) frame \(index): the picture's top moved from \(top) pt")
                return
            }
        }
    }

    /// The bar's keys: each 44 pt tall on Hide Keyboard's center line, the first at the dock's
    /// inset, all above the keyboard's own keys.
    @MainActor
    private func checkBar(_ app: XCUIApplication, page: CGRect, style: String, dockInset: CGFloat = 20) {
        let done = app.buttons["browser.key.done"]
        XCTAssertEqual(done.frame.height, 44, accuracy: 0.5, "\(style): Hide Keyboard is not 44 pt")
        XCTAssertEqual(done.frame.width, 44, accuracy: 0.5, "\(style): Hide Keyboard is not a circle")
        let escape = app.buttons["browser.key.escape"]
        XCTAssertTrue(escape.exists, "\(style): no Escape key\n\(app.debugDescription)")
        XCTAssertEqual(escape.frame.minX, dockInset, accuracy: 4.5, "\(style): the keys do not start at the dock's inset")
        for id in ["escape", "tab", "left", "up", "down", "right"] {
            let key = app.buttons["browser.key.\(id)"]
            XCTAssertTrue(key.exists, "\(style): no \(id) key")
            XCTAssertEqual(key.frame.midY, done.frame.midY, accuracy: 0.5, "\(style): \(id) is off the bar's line")
            XCTAssertGreaterThanOrEqual(key.frame.height, 40, "\(style): \(id) is under 40 pt tall")
        }
        let q = app.keys["q"]
        if q.exists {
            XCTAssertLessThan(done.frame.maxY, q.frame.minY, "\(style): the bar overlaps the keyboard's keys")
        }
    }

    // MARK: Helpers

    @MainActor
    /// `placement`: the developer switch `shell.toolbarPlacement` (DEV builds start at `top`, where
    /// Aziz's cmux INTERNAL build showed the kit's ‹ › under Back).
    private func launch(style: String?, horizontalTabs: Bool = true, placement: String = "top") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-events", "resize",
                                "-cmuxMobile.settings.horizontalTabs", horizontalTabs ? "YES" : "NO",
                                "-devswitch.shell.toolbarPlacement", placement]
        // The shipped key bar unless a variant is asked for: the app stores the last launch's pick, so
        // testKeyBarVariants' `caps` would otherwise draw in the next test's frames.
        app.launchArguments += ["-devswitch.browser.keybar", style ?? "groups"]
        // The app's own appearance setting: the simulator does not follow `XCUIDevice.appearance` on macOS 27 hosts.
        app.launchArguments += ["-cmuxMobile.settings.appearance", XCUIDevice.shared.appearance == .dark ? "dark" : "light"]
        app.launch()
        return app
    }

    /// Waits for the synthetic page's picture; returns the page's frame (the stream view).
    @MainActor
    private func waitForPicture(_ app: XCUIApplication) throws -> CGRect {
        // The stream view: SwiftUI's `browser.stream` identifier is the one the accessibility tree shows.
        let page = app.descendants(matching: .any)["browser.stream"]
        XCTAssertTrue(page.waitForExistence(timeout: 20), "browser page\n\(app.debugDescription)")
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if Pixels(XCUIScreen.main.screenshot()).magentaEdges(y: page.frame.minY + 120) != nil { return page.frame }
            pause(0.2)
        }
        XCTFail("the synthetic page never drew")
        return page.frame
    }

    /// Screenshots as fast as the simulator gives them, for `seconds`.
    @MainActor
    private func burst(seconds: TimeInterval) -> [XCUIScreenshot] {
        var shots: [XCUIScreenshot] = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { shots.append(XCUIScreen.main.screenshot()) }
        return shots
    }

    @MainActor
    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(element)")
        element.tap()
    }

    /// A fresh simulator covers its first letter keyboard with the system's one-time
    /// slide-to-type tip (not the app's; it hid the key bar on a new iPhone 16e): dismissed so
    /// the key bar and the keyboard show.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.5), button.isHittable {
                button.tap()
                pause(0.8)
                return
            }
        }
    }

    /// UI-test pacing between captures (XCTWaiter, no thread sleep).
    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }

    private static func name(_ appearance: XCUIDevice.Appearance) -> String {
        appearance == .dark ? "dark" : "light"
    }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func attachEvery(_ shots: [XCUIScreenshot], _ name: String) {
        for (index, shot) in shots.enumerated() { attach(shot, String(format: "%@-%02d", name, index)) }
    }
}

/// A screenshot's pixels, read in points.
private struct Pixels {
    let data: [UInt8]
    let width: Int
    let height: Int
    let scale: CGFloat

    @MainActor
    init(_ shot: XCUIScreenshot) {
        let image = shot.image
        scale = image.scale
        guard let cg = image.cgImage else {
            data = []
            width = 0
            height = 0
            return
        }
        width = cg.width
        height = cg.height
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }
        data = bytes
    }

    private func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        guard x >= 0, y >= 0, x < width, y < height else { return (0, 0, 0) }
        let i = (y * width + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }

    private func isMagenta(_ x: Int, _ y: Int) -> Bool {
        let p = rgb(x, y)
        return p.r > 170 && p.b > 170 && p.g < 120
    }

    /// The leftmost and rightmost magenta on the row `y` (points), in points.
    func magentaEdges(y: CGFloat) -> (left: CGFloat, right: CGFloat)? {
        let row = Int(y * scale)
        guard let first = (0..<width).first(where: { isMagenta($0, row) }),
              let last = (0..<width).last(where: { isMagenta($0, row) }), last > first else { return nil }
        return (CGFloat(first) / scale, CGFloat(last + 1) / scale)
    }

    /// The page's navy header band.
    func isHeader(x: CGFloat, y: CGFloat) -> Bool {
        let p = rgb(Int(x * scale), Int(y * scale))
        return p.b > 60 && p.r < 60 && p.b > p.r + 30
    }

    /// The first row of the navy header at or below `from` (points), scanning down column `x`.
    func headerTop(x: CGFloat, from: CGFloat) -> CGFloat? {
        let column = Int(x * scale)
        guard let row = (Int(from * scale)..<height).first(where: { row in
            let p = rgb(column, row)
            return p.b > 60 && p.r < 60 && p.b > p.r + 30
        }) else { return nil }
        return CGFloat(row) / scale
    }

    /// The bottom of the picture's green band below `from` (points), scanning down column `x`.
    func greenBand(x: CGFloat, from: CGFloat) -> CGFloat? {
        let column = Int(x * scale)
        var found: Int?
        for row in Int(from * scale)..<height {
            let p = rgb(column, row)
            if p.g > 150 && p.r < 90 && p.b < 90 { found = row } else if found != nil { break }
        }
        return found.map { CGFloat($0 + 1) / scale }
    }
}
