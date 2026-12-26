import XCTest

/// Aziz, 2026-12-22: "the arrow knob in terminals in light mode is white over white." The terminal page takes the
/// Mac's terminal theme, but its dock (key row, composer) was forced dark from when every terminal was dark, and the
/// cursor knob's thumb was a fixed white: on a light theme, dark-style glass over the light page with a white dot on
/// it. The dock now takes the terminal theme's light or dark and the thumb the key labels' ink.
///
/// Each case opens the terminal under one system appearance and one Mac terminal theme, then reads the knob's
/// thumb (the middle of its 28 pt circle) against the glass around it, inside the circle, by median luma, and
/// asks for a contrast ratio of at least 3:1 (WCAG's floor for a control's parts).
final class TerminalKnobContrastUITests: XCTestCase {
    static let minimumContrast = 3.0

    override func setUp() { continueAfterFailure = true }

    @MainActor func testLightSystemLightTerminal() throws { try check(system: .light, theme: "light") }
    @MainActor func testDarkSystemLightTerminal() throws { try check(system: .dark, theme: "light") }
    @MainActor func testLightSystemDarkTerminal() throws { try check(system: .light, theme: "dark") }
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
                                "-cmux-mobile-keybar-reset",
                                "-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                                "-cmux-mobile-mock-mac-theme", theme]
        app.launch()
        defer { app.terminate() }

        // The knob sits between the keyboard key and the compose key (it has no button of its own).
        let keyboardKey = app.buttons["terminal.key.keyboard"].firstMatch
        let composeKey = app.buttons["terminal.key.composer"].firstMatch
        XCTAssertTrue(keyboardKey.waitForExistence(timeout: 30), "\(name): the key row\n\(app.debugDescription)")
        XCTAssertTrue(composeKey.waitForExistence(timeout: 5), "\(name): the compose key\n\(app.debugDescription)")
        let scale = CGFloat(RowPixels(XCUIScreen.main.screenshot().image).width) / app.frame.width
        func median(_ pixels: RowPixels, _ rect: CGRect) -> Double {
            var samples: [Double] = []
            let x0 = Int((rect.minX * scale).rounded()), x1 = max(x0 + 1, Int((rect.maxX * scale).rounded()))
            let y0 = Int((rect.minY * scale).rounded()), y1 = max(y0 + 1, Int((rect.maxY * scale).rounded()))
            for y in y0..<y1 { for x in x0..<x1 { samples.append(pixels.luma(x, y)) } }
            samples.sort()
            return samples.isEmpty ? 0 : samples[samples.count / 2]
        }
        // The page above the row: the theme comes from the mock Mac after the page shows.
        let row = CGRect(x: (keyboardKey.frame.maxX + composeKey.frame.minX) / 2 - 14, y: composeKey.frame.midY - 14, width: 28, height: 28)
        let page = CGRect(x: row.minX, y: row.minY - 60, width: 40, height: 20)
        let end = Date().addingTimeInterval(15)
        var shot = XCUIScreen.main.screenshot()
        while (median(RowPixels(shot.image), page) > 150) != (theme == "light"), Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            shot = XCUIScreen.main.screenshot()
        }
        // The look's springs at rest.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        shot = XCUIScreen.main.screenshot()
        let pixels = RowPixels(shot.image)
        let center = CGPoint(x: row.midX, y: row.midY)
        // The 12 pt thumb's middle, and the glass between it and the rim's marks (radius 11.6) on each axis.
        let thumb = median(pixels, CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6))
        let glass = [CGPoint(x: 8.5, y: 0), CGPoint(x: -8.5, y: 0), CGPoint(x: 0, y: 8.5), CGPoint(x: 0, y: -8.5)]
            .map { median(pixels, CGRect(x: center.x + $0.x - 1, y: center.y + $0.y - 1, width: 2, height: 2)) }
            .sorted()[1...2].reduce(0, +) / 2
        let pageLuma = median(pixels, page)
        let contrast = Self.contrast(thumb, glass)
        let reading = "thumb \(Int(thumb)) glass \(Int(glass)) page \(Int(pageLuma)) contrast \(String(format: "%.2f", contrast)) (knob \(row))"
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "uistate~~knob-contrast~~\(name)~~\(look) \(reading)"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("CMUX_KNOB_CONTRAST \(name) \(reading)")

        XCTAssertEqual(pageLuma > 150, theme == "light", "\(name): the page did not take the \(theme) theme: \(reading)")
        XCTAssertGreaterThanOrEqual(contrast, Self.minimumContrast, "\(name): the knob's thumb does not stand out from its glass: \(reading)")
        // The row reads the page under it: light glass over a light theme, dark over a dark one.
        if theme == "light" {
            XCTAssertGreaterThan(glass, 150, "\(name): the knob's glass is dark over a light terminal: \(reading)")
        } else {
            XCTAssertLessThan(glass, 110, "\(name): the knob's glass is pale over a dark terminal: \(reading)")
        }
    }

    /// WCAG contrast ratio of two lumas (0-255), each taken as a gray.
    static func contrast(_ a: Double, _ b: Double) -> Double {
        func linear(_ value: Double) -> Double {
            let c = value / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let (la, lb) = (linear(a), linear(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}
