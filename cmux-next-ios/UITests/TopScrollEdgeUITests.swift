import XCTest

/// The top scroll edge under the top toolbar, per tab kind (Aziz, 2026-12-03: the system's own scroll
/// edge effect, no drawn gradient or tinted band). Every state is a screenshot, light and dark, scrolled
/// to the top and mid-content (run with `video` for the whole walk, `device=` for another phone):
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=TopScrollEdgeUITests --arg video --artifact artifacts/ios-sim/evidence.zip
///
/// - Agent chat, Chief and lists: the native soft edge over the screen's own background (black in
///   dark, not the Mac theme's chat color: launched with a grey Mac theme, the pixels above the chat
///   are checked).
/// - Local web page: the web view's own edge, as in Safari.
/// - Streamed page: one steady color fills the screen above it, the page's own background (Aziz,
///   2026-12-07: not a color that follows each frame). This synthetic stream sends no `background`, as
///   a Mac from before it, so the phone reads the page's top once and holds it while the hue turns
///   (checked: the pixels above the page stay one color while the page's top row changes). The page's
///   background as the Mac sends it: StreamPageBackgroundUITests.
/// - Terminal: the native edge; a full-screen app (htop, vim): the terminal's background only.
/// - The paged strip on the last tab: the New Tab chip peeks in at the trailing edge, its "+" whole
///   and not dimmed like a neighbor (Aziz, 2026-12-04; a faint "+" read as a disabled control).
final class TopScrollEdgeUITests: XCTestCase {
    override func setUp() {
        // Every state is a screenshot: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testA_WorkspaceTabsLight() { workspace("light") }
    @MainActor func testB_WorkspaceTabsDark() { workspace("dark") }
    @MainActor func testC_StreamLight() { stream("light") }
    @MainActor func testD_StreamDark() { stream("dark") }
    @MainActor func testE_ChiefAndListLight() { chiefAndList("light") }
    @MainActor func testF_ChiefAndListDark() { chiefAndList("dark") }

    // MARK: A workspace's tabs

    @MainActor
    private func workspace(_ a: String) {
        // A Mac theme whose chat look is grey-purple (#1e1e2e): the band this replaced took that color
        // over the black chat (the chat draws `CmuxMobileChatLook.current`, not the Mac's look).
        let app = launch(a, ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-mac-appearance", "mocha"],
                         env: ["CMUX_MOBILE_MOCK_STRIP": "1"])
        defer { app.terminate() }
        app.passFirstRunSetup()
        let strip = app.buttons["workspace.row.ws-strip"], cmux = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(cmux.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        (strip.exists ? strip : cmux).tap()
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 20), "\(a): the workspace\n\(app.debugDescription)")
        pause(2)

        // The agent chat opens at its latest message; then mid-transcript, then its very top.
        shot(app, "\(a)-chat-1-end")
        app.swipeDown()
        pause(1.2)
        shot(app, "\(a)-chat-2-mid")
        scrollToTop(app)
        shot(app, "\(a)-chat-3-top")
        assertTopEdge(app, dark: a == "dark", "\(a) chat at its top")

        // The terminal: live, mid-scrollback, its top.
        if openTab(app, "zsh") {
            pause(2.5)
            shot(app, "\(a)-terminal-1-live")
            app.swipeDown()
            pause(1.2)
            shot(app, "\(a)-terminal-2-mid")
            scrollToTop(app)
            shot(app, "\(a)-terminal-3-top")
            // A full-screen app on the alternate screen: the terminal's background up to the top.
            // The keyboard key brings the keyboard up in the composer, where Return starts a new
            // line; its send button runs the command in the terminal.
            if let toggle = keyboardToggle(app) {
                toggle.tap()
                if app.keyboards.firstMatch.waitForExistence(timeout: 5) {
                    app.typeText(a == "dark" ? "vim README.md" : "htop")
                    let send = app.buttons["terminal.composer.send"]
                    if send.waitForExistence(timeout: 3), send.isEnabled {
                        send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                    } else {
                        XCTFail("\(a): the composer's send button\n\(app.debugDescription)")
                    }
                    pause(2.5)
                    shot(app, "\(a)-tui-1-keyboard")
                    keyboardToggle(app)?.tap()
                    pause(1.5)
                } else {
                    XCTFail("\(a): no keyboard for the terminal")
                }
                shot(app, "\(a)-tui-2-\(a == "dark" ? "vim" : "htop")")
            } else {
                XCTFail("\(a): the terminal's keyboard key\n\(app.debugDescription)")
            }
        }

        // A web page on the phone: its top, then mid-page. Its card shows the loaded page's title
        // ("SwiftUI | Apple Developer Documentation") once it has one, "Swift docs" before.
        if openTab(app, "Swift") {
            pause(8)
            shot(app, "\(a)-web-1-top")
            app.swipeUp()
            pause(1.5)
            shot(app, "\(a)-web-2-mid")
        }

        // The last tab: the strip shows its title, its left neighbor, and the New Tab chip peeking in.
        if openTab(app, "A very long") {
            pause(1.5)
            shot(app, "\(a)-strip-1-last-tab")
            let chip = app.descendants(matching: .any)["tabs.strip"]
            if chip.exists {
                let center = app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: app.frame.midX, dy: chip.frame.midY))
                // One fling to the left rolls onto the New Tab chip, which opens its menu.
                center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)),
                             withVelocity: 2000, thenHoldForDuration: 0)
                pause(1.2)
                shot(app, "\(a)-strip-2-new-tab")
            }
        }
    }

    // MARK: A streamed page

    /// The synthetic stream (`-cmux-mobile-browser-events video`): real H.264 through the production
    /// decoder, its background hue turning every frame. The screen above the page holds one color
    /// (read once from the page's top, as for a Mac that sends no `background`) while the hue turns.
    @MainActor
    private func stream(_ a: String) {
        let app = launch(a, ["-cmux-mobile-browser-events", "video"])
        defer { app.terminate() }
        let page = app.descendants(matching: .any)["browser.stream"]
        XCTAssertTrue(page.waitForExistence(timeout: 20), "\(a): the streamed page\n\(app.debugDescription)")
        pause(3)
        var edges: [Pixels.RGB] = []
        var tops: [String] = []
        for n in 1...4 {
            let screenshot = app.screenshot()
            let pixels = Pixels(screenshot, points: app.frame.size)
            let edge = pixels.median(y: 4, xs: [0.3, 0.5, 0.7].map { $0 * app.frame.width })
            let top = pixels.pageTop(from: page.frame.minY, xs: stride(from: 0.15, through: 0.85, by: 0.1).map { $0 * app.frame.width })
            edges.append(edge)
            tops.append(top.hex)
            print("CMUX_TOP_EDGE stream \(a) \(n): edge=\(edge.hex) page=\(top.hex) pageMinY=\(page.frame.minY)")
            XCTAssertGreaterThan(edge.brightest, 0.06, "\(a) stream \(n): the page's color above it, not black (\(edge.hex))")
            XCTAssertLessThan(edge.distance(to: edges[0]), 0.04, "\(a) stream \(n): the screen above the page holds one color (\(edges[0].hex)), not \(edge.hex)")
            let shot = XCTAttachment(screenshot: screenshot)
            shot.name = "edge-\(a)-stream-\(n)"
            shot.lifetime = .keepAlways
            add(shot)
            pause(0.7)
        }
        // The hue turns under it: the held color is not a still page.
        XCTAssertGreaterThan(Set(tops.map { $0.prefix(6) }).count, 1, "\(a): the page's top changed: \(tops)")
    }

    // MARK: Chief and a list

    @MainActor
    private func chiefAndList(_ a: String) {
        var app = launch(a, ["-cmux-mobile-demo", "chief-open"])
        pause(6)
        shot(app, "\(a)-chief-1-end")
        app.swipeDown()
        pause(1.2)
        shot(app, "\(a)-chief-2-mid")
        scrollToTop(app)
        shot(app, "\(a)-chief-3-top")
        app.terminate()

        // The list: Workspaces' (the Chief tab is a conversation now, above).
        app = launch(a, ["-cmux-mobile-tab", "workspaces"],
                     env: ["CMUX_MOBILE_LIST_SCREEN": "workspaces", "CMUX_MOBILE_LIST_COUNT": "16", "CMUX_MOBILE_LIST_PASSES": "0"])
        defer { app.terminate() }
        pause(4)
        shot(app, "\(a)-list-1-top")
        app.swipeUp()
        pause(1.5)
        shot(app, "\(a)-list-2-mid")
        assertTopEdge(app, dark: a == "dark", "\(a) list scrolled")
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ appearance: String, _ arguments: [String], env: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top"] + arguments
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    private func tabsButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
    }

    /// Opens the tab whose grid card's title starts with `title`, from the grid.
    @MainActor
    private func openTab(_ app: XCUIApplication, _ title: String) -> Bool {
        let tabs = tabsButton(app)
        guard tabs.waitForExistence(timeout: 10) else {
            XCTFail("Tabs\n\(app.debugDescription)")
            return false
        }
        tabs.tap()
        _ = app.staticTexts["workspace.grid.title"].waitForExistence(timeout: 10)
        pause(1.5)
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH ', tab'", title)).firstMatch
        guard card.waitForExistence(timeout: 5) else {
            XCTFail("\(title)'s card\n\(app.debugDescription)")
            return false
        }
        // A card's accessibility frame runs past its picture and title (448 pt for a 320 pt card on
        // a 17 Pro Max): a tap low in it lands between rows. Tap inside the picture, below the top
        // that the grid's header can cover at the largest text size, until the grid closes.
        let grid = app.staticTexts["workspace.grid.title"]
        for dy in [0.35, 0.2, 0.5] where grid.exists {
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
            _ = grid.waitForNonExistence(timeout: 3)
        }
        pause(1.5)
        XCTAssertFalse(grid.exists, "\(title): the card opened its tab\n\(app.debugDescription)")
        return !grid.exists
    }

    /// The key row's keyboard key, tapped at its center. Its `isHittable` was false while it showed
    /// at its place in the key row (2026-12-04, iPhone 17 Pro, 17 Pro Max and 16e), so a lookup
    /// filtered on it found nothing.
    @MainActor
    private func keyboardToggle(_ app: XCUIApplication) -> XCUICoordinate? {
        let key = app.buttons["terminal.key.keyboard"]
        guard key.waitForExistence(timeout: 5), !key.frame.isEmpty else { return nil }
        return key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    }

    @MainActor
    private func scrollToTop(_ app: XCUIApplication) {
        for _ in 0..<8 { app.swipeDown(velocity: .fast) }
        pause(1.5)
    }

    /// The pixels above the content, under the status bar: the screen's own background, black in dark
    /// and white in light (the band this replaced was the Mac theme's chat color, #1e1e2e here). A
    /// drawn band covers the whole width; the system's soft edge over a scrolled list lets words show
    /// through faintly with the ground between them (iPhone 16e: a row's text sat under the status
    /// bar and a median of three points landed on it, #151614). So the row is read at nine points
    /// and its darkest (dark) or lightest (light) point must be the ground.
    @MainActor
    private func assertTopEdge(_ app: XCUIApplication, dark: Bool, _ label: String) {
        let pixels = Pixels(app.screenshot(), points: app.frame.size)
        let row = stride(from: 0.1, through: 0.9, by: 0.1).map { pixels.at(x: $0 * app.frame.width, y: 4) }
        print("CMUX_TOP_EDGE \(label): row=\(row.map(\.hex).joined(separator: " "))")
        if dark {
            let ground = row.min { $0.brightest < $1.brightest }!
            XCTAssertLessThan(ground.brightest, 0.06, "\(label): black above the content (\(ground.hex)), not a grey band")
        } else {
            let ground = row.max { min($0.r, $0.g, $0.b) < min($1.r, $1.g, $1.b) }!
            XCTAssertGreaterThan(min(ground.r, ground.g, ground.b), 0.85, "\(label): the light ground above the content (\(ground.hex)), not a dark band")
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("CMUX_TOP_EDGE_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "edge-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}

/// A screenshot's RGBA pixels, read in points.
private struct Pixels {
    struct RGB {
        var r: Double, g: Double, b: Double
        var brightest: Double { max(r, g, b) }
        var hex: String { String(format: "#%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255)) }
        func distance(to other: RGB) -> Double { max(abs(r - other.r), abs(g - other.g), abs(b - other.b)) }
    }

    let bytes: [UInt8]
    let width: Int
    let height: Int
    let scale: CGFloat

    init(_ screenshot: XCUIScreenshot, points: CGSize) {
        let image = screenshot.image.cgImage!
        width = image.width
        height = image.height
        scale = CGFloat(image.width) / max(1, points.width)
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        data.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        bytes = data
    }

    func at(x: CGFloat, y: CGFloat) -> RGB {
        let px = min(width - 1, max(0, Int(x * scale))), py = min(height - 1, max(0, Int(y * scale)))
        let i = (py * width + px) * 4
        return RGB(r: Double(bytes[i]) / 255, g: Double(bytes[i + 1]) / 255, b: Double(bytes[i + 2]) / 255)
    }

    /// Per channel median across `xs` on row `y`: a word or a moving bar does not decide it.
    func median(y: CGFloat, xs: [CGFloat]) -> RGB {
        let samples = xs.map { at(x: $0, y: y) }
        func mid(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        return RGB(r: mid(samples.map(\.r)), g: mid(samples.map(\.g)), b: mid(samples.map(\.b)))
    }

    /// The page's first row with a picture (past a black letterbox), a few points into the page.
    func pageTop(from minY: CGFloat, xs: [CGFloat]) -> RGB {
        var y = minY + 3
        while y < minY + 120 {
            let row = median(y: y, xs: xs)
            if row.brightest > 0.06 { return median(y: y + 3, xs: xs) }
            y += 2
        }
        return median(y: minY + 3, xs: xs)
    }
}
