import XCTest

/// The New Tab chip always peeks in at the paged strip's trailing edge (Aziz, 2026-12-04: "the new tab
/// chip is pretty unobvious to the user unless they scroll here. ensure that a part of it is always
/// visible"): held there until the row brings it in (`PagedTabStrip.newTabPeek`). Light and dark; run
/// with `video` and `device=iPhone,17,Pro` or `device=iPhone,16e`:
///
///     cmux-ci run --class simulator $(~/.cmux/ios-next/pin-proof.sh) --script scripts/ci/cmux-next-ios-sim.sh \
///       --ref SHA --arg test --arg ui=NewTabPeekUITests --arg video --artifact artifacts/ios-sim/evidence.zip
///
/// - At rest with 1, 2 and 6 tabs, and the mixed nine (whose first chip is as wide as a chip gets), on
///   the first tab and on the last: the chip's "+" is inside the strip and reads (its pixels stand out
///   from the bar's), and the current tab's chip stays clear of it, centered.
/// - With 6 tabs, a scroll: the row moves under the held chip (each drag holds a second before it
///   lifts, for the recording), then a tap on the peeking chip rolls the row to it and opens the New Tab
///   menu.
final class NewTabPeekUITests: XCTestCase {
    override func setUp() {
        // Every state is a screenshot: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testPeekLight() { run("light") }
    @MainActor func testPeekDark() { run("dark") }

    @MainActor
    private func run(_ a: String) {
        // 0: the mock's nine tabs in three panes.
        for tabs in [1, 2, 6, 0] {
            let name = "\(a)-\(tabs == 0 ? "mixed9" : "\(tabs)tabs")"
            let app = open(a, tabs: tabs)
            let strip = app.descendants(matching: .any)["tabs.strip"]
            guard strip.waitForExistence(timeout: 15) else {
                XCTFail("\(name): the strip\n\(app.debugDescription)")
                app.terminate()
                continue
            }
            pause(1.2)
            let count = (rowCount(strip) ?? 1) - 1
            XCTAssertEqual(count, tabs == 0 ? 9 : tabs, "\(name): the tabs, then New Tab: \(value(strip))")
            checkPeek(app, strip, "\(name)-1-first-tab")
            if tabs == 6 { scrollAndTap(app, strip, name) }
            if count > 1 {
                let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
                for _ in 1..<count {
                    drag(center, by: -120, velocity: 2000, hold: 0)
                    pause(0.9)
                }
                XCTAssertTrue(value(strip).contains("centered \(count - 1) of"), "\(name): on the last tab: \(value(strip))")
                pause(0.5)
                checkPeek(app, strip, "\(name)-2-last-tab")
            }
            app.terminate()
        }
    }

    /// A slow drag a page and a half each way, held a second before it lifts (the row slides under the
    /// held New Tab chip, which stays put), then a tap on the peeking chip: the row rolls to it and its
    /// menu opens; a tap outside closes it and the row rolls back.
    @MainActor
    private func scrollAndTap(_ app: XCUIApplication, _ strip: XCUIElement, _ name: String) {
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let heldBefore = newTabFrame(app)?.minX
        drag(center, by: -170, velocity: 250, hold: 1.0)
        pause(1.0)
        shot(app, "\(name)-3-scrolled")
        XCTAssertTrue(value(strip).contains("centered 1 of"), "\(name): a drag pages one tab: \(value(strip))")
        if let heldBefore, let heldAfter = newTabFrame(app)?.minX {
            XCTAssertEqual(heldAfter, heldBefore, accuracy: 3, "\(name): the New Tab chip stays held while the row moves")
        }
        drag(center, by: 170, velocity: 250, hold: 1.0)
        pause(1.0)
        XCTAssertTrue(value(strip).contains("centered 0 of"), "\(name): a drag back pages back: \(value(strip))")

        guard let chip = newTabFrame(app) else { return XCTFail("\(name): no New Tab chip\n\(app.debugDescription)") }
        // Its "+", where a person taps it.
        let at = CGPoint(x: chip.minX + 25, y: strip.frame.midY)
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        if tabs.exists { XCTAssertLessThan(at.x, tabs.frame.minX, "\(name): the + is left of the Tabs button") }
        attachNote("\(name)-tap", "tap at \(at); New Tab \(chip); strip \(strip.frame) \(value(strip))")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: at.x, dy: at.y)).tap()
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 4), "\(name): a tap on the peeking chip opens the New Tab menu: \(value(strip))")
        pause(0.6)
        shot(app, "\(name)-4-tapped-new-tab")
        XCTAssertTrue(value(strip).contains("tap 6 from 0"), "\(name): the tap was New Tab's: \(value(strip))")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
        pause(1.2)
        XCTAssertFalse(menu.exists, "\(name): a tap outside closes the menu")
        XCTAssertTrue(value(strip).contains("centered 0 of"), "\(name): the row rolls back to the tab: \(value(strip))")
        shot(app, "\(name)-5-menu-closed")
    }

    /// The New Tab chip at rest: its "+" inside the strip, standing out from the bar, and the current
    /// tab's chip centered and clear of it.
    @MainActor
    private func checkPeek(_ app: XCUIApplication, _ strip: XCUIElement, _ name: String) {
        let screenshot = app.screenshot()
        attach(screenshot, name)
        guard let chip = newTabFrame(app) else { return XCTFail("\(name): no New Tab chip\n\(app.debugDescription)") }
        let s = strip.frame
        // The "+" sits 16 pt (and the label's 2 pt of slack) into the chip, about 16 pt wide.
        let plus = CGRect(x: chip.minX + 16, y: s.midY - 9, width: 18, height: 18)
        XCTAssertLessThanOrEqual(plus.maxX, s.maxX - 4, "\(name): the New Tab chip's + is inside the strip: chip \(chip), strip \(s)")
        let spread = luminanceSpread(screenshot.image, in: plus)
        XCTAssertGreaterThan(spread, 0.4, "\(name): the + reads (light-to-dark spread \(spread) in \(plus))")
        XCTAssertTrue(value(strip).contains("centered"), "\(name): the current tab's chip is centered: \(value(strip))")
        let active = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.' AND selected == true")).firstMatch
        if active.exists {
            XCTAssertLessThanOrEqual(active.frame.maxX, plus.minX, "\(name): the current tab's chip \(active.frame) is clear of the + \(plus)")
        }
        attachNote("\(name)-frames", "strip \(s); New Tab \(chip); + \(plus) spread \(String(format: "%.2f", spread)); "
                   + "current \(active.exists ? "\(active.frame)" : "-"); \(value(strip))")
    }

    // MARK: Helpers

    @MainActor
    private func open(_ appearance: String, tabs: Int) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        if tabs > 0 { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "\(tabs)" }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    @MainActor
    private func newTabFrame(_ app: XCUIApplication) -> CGRect? {
        let chip = app.descendants(matching: .any)["tabs.strip.new"]
        return chip.exists ? chip.frame : nil
    }

    /// A drag on the strip `dx` points long, held `hold` seconds before it lifts.
    @MainActor
    private func drag(_ center: XCUICoordinate, by dx: CGFloat, velocity: CGFloat, hold: TimeInterval) {
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: dx, dy: 0)),
                     withVelocity: XCUIGestureVelocity(rawValue: velocity), thenHoldForDuration: hold)
    }

    @MainActor
    private func value(_ strip: XCUIElement) -> String { strip.value as? String ?? "-" }

    /// How many chips the row has (New Tab included), from the strip's value ("... centered 3 of 10; ...").
    @MainActor
    private func rowCount(_ strip: XCUIElement) -> Int? {
        let value = value(strip)
        guard let range = value.range(of: #" of (\d+)"#, options: .regularExpression) else { return nil }
        return Int(value[range].dropFirst(4))
    }

    /// The brightest pixel's luminance less the darkest's in `rect` (points): a glyph on the bar is
    /// near 1 in either appearance, an empty bar or a faint ghost far less.
    private func luminanceSpread(_ image: UIImage, in rect: CGRect) -> Double {
        guard let cg = image.cgImage else { return 0 }
        let scale = CGFloat(cg.width) / image.size.width
        let px = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        let w = Int(px.width), h = Int(px.height)
        guard w > 0, h > 0, let crop = cg.cropping(to: px) else { return 0 }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0 }
        var low = 1.0, high = 0.0
        for i in stride(from: 0, to: data.count, by: 4) {
            let l = (0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])) / 255
            low = min(low, l)
            high = max(high, l)
        }
        return high - low
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        attach(app.screenshot(), name)
    }

    @MainActor
    private func attach(_ screenshot: XCUIScreenshot, _ name: String) {
        // Wall clock of the shot, to find it in the step's screen recording.
        print("CMUX_PEEK_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: screenshot)
        a.name = "peek-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    @MainActor
    private func attachNote(_ name: String, _ text: String) {
        print("CMUX_PEEK \(name) \(text)")
        let a = XCTAttachment(string: text)
        a.name = "peek-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
