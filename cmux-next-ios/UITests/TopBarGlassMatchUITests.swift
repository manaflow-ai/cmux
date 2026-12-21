import XCTest

/// On iPhone a pushed workspace's Back and Tabs are the navigation bar's own items, and the tab strip
/// (the title capsule) sits between them. The strip takes the page's light or dark from the color under
/// it (`TabsKitTab.toolbarColorScheme`), so a dark terminal theme in light mode draws a dark capsule.
/// Back and Tabs followed the system appearance instead: pale, near-opaque discs either side of the dark
/// capsule over the same dark terminal (and dark discs beside a light capsule over a light theme in dark
/// mode). All three must be the same glass over the same page.
///
/// Each case opens the terminal under one system appearance and one Mac terminal theme, then compares
/// the glass behind Back and Tabs with the glass of the active strip chip, by the median luma of each
/// (the symbols and the title are a minority of their pixels).
final class TopBarGlassMatchUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testLightSystemDarkTerminal() throws { try check(system: .light, theme: "dark") }
    @MainActor func testDarkSystemLightTerminal() throws { try check(system: .dark, theme: "light") }
    @MainActor func testLightSystemLightTerminal() throws { try check(system: .light, theme: "light") }
    @MainActor func testDarkSystemDarkTerminal() throws { try check(system: .dark, theme: "dark") }

    @MainActor
    private func check(system: XCUIDevice.Appearance, theme: String) throws {
        let device = XCUIDevice.shared
        let oldAppearance = device.appearance
        defer { device.appearance = oldAppearance }
        device.orientation = .portrait
        device.appearance = system
        let look = system == .dark ? "dark" : "light"
        let name = "\(look)-system-\(theme)-terminal"
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-term-no-intro", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                                "-cmux-mobile-mock-mac-theme", theme]
        app.launch()
        defer { app.terminate() }

        // The navigation bar's items; on iOS 26, where the bar keeps the window's glass, the strip's own
        // pair while the page's light or dark differs from the window's (`WorkspaceScreen.stripOwnsButtons`).
        let tabs = app.buttons["workspace.tabs"].firstMatch
        XCTAssertTrue(tabs.wait(for: \.isHittable, toEqual: true, timeout: 30), "\(name): Tabs\n\(app.debugDescription)")
        let chip = app.descendants(matching: .any)["tabs.strip.chip.t-zsh"].firstMatch
        XCTAssertTrue(chip.wait(for: \.isSelected, toEqual: true, timeout: 15), "\(name): the terminal's chip\n\(app.debugDescription)")
        // Pixels per point: the screenshot's width over the window's.
        let scale = CGFloat(RowPixels(XCUIScreen.main.screenshot().image).width) / app.frame.width
        // A 26 pt square at a button's center (inside its 44 pt circle), and the chip less its rim.
        func center(_ frame: CGRect) -> CGRect { CGRect(x: frame.midX - 13, y: frame.midY - 13, width: 26, height: 26) }
        func median(_ pixels: RowPixels, _ rect: CGRect) -> Double {
            var samples: [Double] = []
            let x0 = Int((rect.minX * scale).rounded()), x1 = Int((rect.maxX * scale).rounded())
            let y0 = Int((rect.minY * scale).rounded()), y1 = Int((rect.maxY * scale).rounded())
            for y in stride(from: y0, to: y1, by: 2) { for x in stride(from: x0, to: x1, by: 2) { samples.append(pixels.luma(x, y)) } }
            samples.sort()
            return samples.isEmpty ? 0 : samples[samples.count / 2]
        }
        func reads(_ value: Double, dark: Bool) -> Bool { dark ? value < 110 : value > 150 }
        /// Screenshots until `done` holds of one, or `timeout` passes; the last one either way.
        func settle(timeout: TimeInterval, _ done: (RowPixels) -> Bool) -> XCUIScreenshot {
            let end = Date().addingTimeInterval(timeout)
            var shot = XCUIScreen.main.screenshot()
            while !done(RowPixels(shot.image)), Date() < end {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
                shot = XCUIScreen.main.screenshot()
            }
            return shot
        }
        // The theme comes from the mock Mac after the page shows: wait for the strip to take it (the
        // bar's appearance changes in the same update).
        let chipRect = chip.frame.insetBy(dx: 6, dy: 6)
        let screen = settle(timeout: 15) { reads(median($0, chipRect), dark: theme == "dark") }
        let stripBack = app.buttons["workspace.back"].firstMatch
        let back = stripBack.exists ? stripBack : app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 10), "\(name): Back\n\(app.debugDescription)")
        // One Back and one Tabs: never the bar's and the strip's both.
        XCTAssertEqual(app.buttons.matching(identifier: "workspace.tabs").allElementsBoundByIndex.filter(\.isHittable).count, 1,
                       "\(name): two Tabs\n\(app.debugDescription)")
        if stripBack.exists {
            XCTAssertFalse(app.navigationBars.buttons["BackButton"].exists, "\(name): the bar's Back beside the strip's")
        }
        let pixels = RowPixels(screen.image)
        let backGlass = median(pixels, center(back.frame))
        let tabsGlass = median(pixels, center(tabs.frame))
        let chipGlass = median(pixels, chipRect)
        let reading = "\(stripBack.exists ? "strip" : "bar") back \(Int(backGlass)) tabs \(Int(tabsGlass)) chip \(Int(chipGlass)) (back \(back.frame), tabs \(tabs.frame), chip \(chip.frame))"
        let shot = XCTAttachment(screenshot: screen)
        shot.name = "top-bar-\(name) \(reading)"
        shot.lifetime = .keepAlways
        add(shot)
        print("CMUX_TOP_BAR_GLASS \(name) \(reading)")

        // The same glass over the same page: within a small luma step of the chip's.
        XCTAssertLessThan(abs(backGlass - chipGlass), 40, "\(name): Back's glass is not the title's: \(reading)")
        XCTAssertLessThan(abs(tabsGlass - chipGlass), 40, "\(name): Tabs' glass is not the title's: \(reading)")
        // The strip's pair (iOS 26) sits where the bar's does: 44 pt circles 16 pt in from each edge,
        // centered 4 pt above the strip's middle, so nothing moves when a page of the other appearance
        // swaps one pair for the other.
        XCTAssertEqual(back.frame.midX, 16 + 22, accuracy: 2, "\(name): Back's place: \(reading)")
        XCTAssertEqual(tabs.frame.midX, app.frame.width - 16 - 22, accuracy: 2, "\(name): Tabs' place: \(reading)")
        XCTAssertEqual(back.frame.midY, chip.frame.midY - 4, accuracy: 2, "\(name): Back's place: \(reading)")
        XCTAssertEqual(tabs.frame.midY, chip.frame.midY - 4, accuracy: 2, "\(name): Tabs' place: \(reading)")
        // And all three read the page under them: dark over a dark theme, light over a light one.
        for (label, value) in [("back", backGlass), ("tabs", tabsGlass), ("chip", chipGlass)] {
            if theme == "dark" {
                XCTAssertLessThan(value, 110, "\(name): \(label) is pale over a dark terminal: \(reading)")
            } else {
                XCTAssertGreaterThan(value, 150, "\(name): \(label) is dark over a light terminal: \(reading)")
            }
        }

        // Back to the list: its bar is the window's light or dark again (the page's appearance was
        // the bar's only while the page was on top). Frames mid-pop show the morph.
        back.tap()
        for step in 1...2 {
            let frame = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            frame.name = "top-bar-\(name)-pop-\(step)"
            frame.lifetime = .keepAlways
            add(frame)
        }
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 15), "\(name): Back did not reach Workspaces")
        let items = app.navigationBars.buttons.allElementsBoundByIndex.filter { $0.isHittable && $0.frame.width <= 60 }
        XCTAssertFalse(items.isEmpty, "\(name): the list's bar has no buttons\n\(app.debugDescription)")
        let frames = items.map(\.frame)
        let list = settle(timeout: 5) { pixels in frames.allSatisfy { reads(median(pixels, center($0)), dark: system == .dark) } }
        let listPixels = RowPixels(list.image)
        var listReading: [String] = []
        for item in items {
            let value = median(listPixels, center(item.frame))
            listReading.append("\(item.identifier.isEmpty ? item.label : item.identifier) \(Int(value))")
            XCTAssertTrue(reads(value, dark: system == .dark),
                          "\(name): the list's \(item.label) kept the page's glass, not the window's: \(listReading)")
        }
        let listShot = XCTAttachment(screenshot: list)
        listShot.name = "top-bar-\(name)-list \(listReading.joined(separator: ", "))"
        listShot.lifetime = .keepAlways
        add(listShot)
    }
}
