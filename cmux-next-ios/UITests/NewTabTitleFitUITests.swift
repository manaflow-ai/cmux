import XCTest

/// The top bar never shows the New Tab chip's title cut under Tabs (App Store frames, 2026-12-05: "+ Ne"
/// beside a Codex terminal titled "bakery-site", "+ N" beside "Claude Code"). Beside the current tab, or
/// held at the trailing edge, the chip is its "+" alone; its title shows once the row brings the whole
/// chip in (`StripPaging.lastTitleOpacity`). Every frame is checked from its pixels: a chip past the strip's
/// end shows no title ink between its "+" and that end, a chip in view shows its whole title
/// (`assertTitleWholeOrHidden`; before the fix it fails on "bakery-site", "Claude Code" and "zsh"). The
/// frames and their notes are the visual proof. Run it at the base and at the head, with `video`, once per
/// phone (`device=iPhone,17,Pro,Max`, `device=iPhone,17,Pro`, `device=iPhone,16e`):
///
///     scripts/ios-live/ios-live test --ref SHA test ui=NewTabTitleFitUITests video device=iPhone,17,Pro,Max
///
/// - Each scene at rest, light and dark: the titles agents set ("bakery-site", "Claude Code"), an agent
///   chat with a long title, a web page, a short title, and the first of four tabs (New Tab held).
/// - The two agent titles at the largest text size (the bar's sizes are fixed; nothing may move).
/// - A swipe past the last tab onto New Tab (its title comes in whole, its menu opens), a tap outside
///   (back to the tab), then a tap on the "+" (the menu again).
final class NewTabTitleFitUITests: XCTestCase {
    /// A scene: its name, the workspace's tabs (`KIND:TITLE|...`, "_" for a space; MockData's
    /// `CMUX_MOBILE_MOCK_STRIP_TITLES`) and the current tab (nil: the last).
    private struct Scene {
        var name: String
        var tabs: String
        var active: Int? = nil
    }

    private static let scenes = [
        Scene(name: "codex-terminal", tabs: "terminal:bakery-site"),
        Scene(name: "claude-terminal", tabs: "terminal:Claude_Code"),
        Scene(name: "agent-chat", tabs: "terminal:bakery-site|agent:On_phones_the_four_menu_cards_get_squeezed_into_narrow_columns"),
        Scene(name: "browser", tabs: "browser:localhost:5173"),
        Scene(name: "short-title", tabs: "terminal:zsh"),
        Scene(name: "held-first-of-four", tabs: "terminal:Claude_Code|agent:Fix_the_menu_grid|browser:localhost:5173|terminal:zsh",
              active: 0),
    ]

    override func setUp() {
        // Every state is a frame: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testAtRestDark() { atRest("dark") }
    @MainActor func testAtRestLight() { atRest("light") }

    /// The two agent titles at the largest accessibility text size.
    @MainActor func testLargestText() {
        for (scene, appearance) in [(Self.scenes[0], "dark"), (Self.scenes[1], "light")] {
            let app = open(scene, appearance, largestText: true)
            capture(app, "\(appearance)-ax5-\(scene.name)")
            app.terminate()
        }
    }

    /// Onto New Tab and back, then a tap on its "+", in the recording.
    @MainActor func testSwipeOntoNewTab() {
        for appearance in ["dark", "light"] {
            let scene = Self.scenes[0]
            let app = open(scene, appearance)
            guard let strip = strip(app) else { continue }
            capture(app, "\(appearance)-motion-1-at-rest")
            let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
            // A slow swipe past the last tab, held a moment before it lifts: the chip comes in.
            center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -150, dy: 0)),
                         withVelocity: XCUIGestureVelocity(rawValue: 300), thenHoldForDuration: 0.8)
            pause(1.2)
            capture(app, "\(appearance)-motion-2-on-new-tab")
            // A tap outside the menu: back on the tab.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
            pause(1.4)
            capture(app, "\(appearance)-motion-3-back")
            // A tap on the "+": the row rolls to the chip and its menu opens.
            if let chip = newTabFrame(app) {
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: chip.minX + 25, dy: strip.frame.midY)).tap()
                pause(1.2)
                capture(app, "\(appearance)-motion-4-tapped-plus")
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
                pause(1.2)
            }
            app.terminate()
        }
    }

    @MainActor
    private func atRest(_ appearance: String) {
        for scene in Self.scenes {
            let app = open(scene, appearance)
            capture(app, "\(appearance)-\(scene.name)")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor
    private func open(_ scene: Scene, _ appearance: String, largestText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TITLES"] = scene.tabs
        if let active = scene.active { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_ACTIVE"] = "\(active)" }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        if row.waitForExistence(timeout: 30) {
            row.tap()
        } else {
            note("\(scene.name)-open", "no workspace row\n\(app.debugDescription)")
        }
        _ = strip(app)
        pause(1.5)
        return app
    }

    @MainActor
    private func strip(_ app: XCUIApplication) -> XCUIElement? {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 15) else {
            note("strip", "no strip\n\(app.debugDescription)")
            return nil
        }
        return strip
    }

    @MainActor
    private func newTabFrame(_ app: XCUIApplication) -> CGRect? {
        let chip = app.descendants(matching: .any)["tabs.strip.new"]
        return chip.exists ? chip.frame : nil
    }

    /// The screen, and where the strip, the current chip, New Tab and Tabs are; then the check on what it
    /// shows of New Tab's title (`assertTitleWholeOrHidden`).
    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let screenshot = app.screenshot()
        print("CMUX_FIT_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: screenshot)
        a.name = "fit-\(name)"
        a.lifetime = .keepAlways
        add(a)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let active = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.' AND selected == true")).firstMatch
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        let chip = newTabFrame(app)
        note("\(name)-frames", "strip \(strip.exists ? "\(strip.frame) \(strip.value as? String ?? "-")" : "-"); "
             + "current \(active.exists ? "\(active.frame)" : "-"); New Tab \(chip.map { "\($0)" } ?? "-"); "
             + "Tabs \(tabs.exists ? "\(tabs.frame)" : "-")")
        if strip.exists, let chip {
            assertTitleWholeOrHidden(screenshot, app: app, chip: chip,
                                     end: min(strip.frame.maxX, tabs.exists ? tabs.frame.minX : .infinity), name)
        }
    }

    /// New Tab's title is drawn whole or not at all, read from the screenshot's pixels (the chip's frame is the
    /// same either way). When the chip runs past the strip's end (`end`), no title may show between its "+" and
    /// that end: the App Store frames showed "+ Ne" and "+ N" there. When the chip fits, its whole title shows.
    /// The title starts past `chip.minX + 38` (inset 16, the "+" about 18, gap 7) and is read on its text line.
    @MainActor
    private func assertTitleWholeOrHidden(_ shot: XCUIScreenshot, app: XCUIApplication, chip: CGRect, end: CGFloat,
                                          _ name: String) {
        let from = chip.minX + 38
        let fits = chip.maxX <= end
        let to = fits ? chip.maxX - 16 : end - 1
        guard to - from >= 4 else { return }
        let ink = titleInk(shot, app: app, x: from ... to, y: (chip.midY - 7) ... (chip.midY + 7))
        let place = "x \(Int(from))...\(Int(to)) pt, chip \(chip), strip end \(end)"
        note("\(name)-title-ink", "\(ink) px of title ink at \(place); \(fits ? "chip fits" : "chip past the end")")
        if fits {
            XCTAssertGreaterThanOrEqual(ink, 60, "\(name): New Tab is all in view but its title does not show (\(place))")
        } else {
            XCTAssertLessThan(ink, 20, "\(name): New Tab's title shows cut by the strip's end (\(ink) px at \(place))")
        }
    }

    /// How many pixels of the screenshot in the rect (points) stand out from its median luminance by a third or
    /// more: glyph strokes, on a dark terminal, a light page or glass alike.
    @MainActor
    private func titleInk(_ shot: XCUIScreenshot, app: XCUIApplication, x: ClosedRange<CGFloat>,
                          y: ClosedRange<CGFloat>) -> Int {
        guard let image = shot.image.cgImage, app.frame.width > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            return 0
        }
        let scale = CGFloat(image.width) / app.frame.width
        let rect = CGRect(x: x.lowerBound * scale, y: y.lowerBound * scale,
                          width: (x.upperBound - x.lowerBound) * scale, height: (y.upperBound - y.lowerBound) * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return 0 }
        let w = crop.width, h = crop.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0 }
        let lum = stride(from: 0, to: px.count, by: 4).map {
            (0.2126 * Double(px[$0]) + 0.7152 * Double(px[$0 + 1]) + 0.0722 * Double(px[$0 + 2])) / 255
        }
        let median = lum.sorted()[lum.count / 2]
        return lum.filter { abs($0 - median) >= 0.33 }.count
    }

    @MainActor
    private func note(_ name: String, _ text: String) {
        print("CMUX_FIT \(name) \(text)")
        let a = XCTAttachment(string: text)
        a.name = "fit-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
