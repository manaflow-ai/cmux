import UIKit
import XCTest

/// Aziz, 2026-12-05, iPhone 17 Pro Max, dark: "the border is still drawn around the composer bar
/// edges when the text is long enough." The terminal composer's field, grown past about three
/// lines, drew a lighter fill and a bright rim on every side, and Chief's field did the same.
/// Both fields' glass sat inside the view that carries the transcript's bottom
/// `UIScrollEdgeElementContainerInteraction`. Glass in such a container takes the scroll edge's
/// own glass style, and on iOS 26 that style turns a glass shape taller than about 70 pt into a
/// lighter material with a brighter rim (iOS 26.5, 17 Pro Max, over black: a 40 pt field 25 fill
/// and 54 rim, 84 pt 46 and 82-89, 326 pt 33 and 77). Out of the container the field keeps the
/// regular glass, as the agent chat's card does (17 fill and 55 rim at 200 pt).
///
/// Grows each composer from one line to its tallest, scrolls inside it and puts the keyboard down
/// (in light, dark and at the largest text size), and reads the field's fill and its rim at the left, right, top and bottom edges (and the circle
/// beside it) in every frame. Each state's fill and rim stay within a few levels of the
/// one-line field's. Frames, numbers and the edge probe's report (`-cmux-scroll-edge-probe`: the
/// bottom edge's containers and UIKit's edge views) are attachments for the PR's crops. On iOS 27 the
/// material does not change with size, so the test passes there with or without the fix.
///
/// Aziz, 2026-12-06, TestFlight on iOS 26.4: "I still [see the] glass border change after 7 lines".
/// Out of the scroll edge, iOS 26's glass still draws a shape by its own height (a 40-64 pt field
/// 26 fill and 56-57 rim over a 27 gray, 84 pt 34 and 63-70, from about 200 pt 68 on every edge),
/// and the first test read only 2, 3, 6, 10 and 16 lines against a rim tolerance of 17. The terminal
/// field now draws the one-line look itself on iOS 26 (`ComposerFieldSurface`), and its test reads
/// every line, each edge within `steadyDrift` of the one-line field.
///
/// Chief's message box and New Message's (one `ConversationComposerView`) showed the same curve on
/// iOS 26.5: fill 19 and rim 46-47 at one line, 28 and 58-60 at three, 16 and 54-55 from about nine
/// on, and the first test read only 1, 3, 6 and 16 lines against the loose drift. Over a dark
/// background on iOS 26 both fields are the system's glass up to two lines, where it keeps the
/// one-line look by itself (40 and 60 pt: fill 19, sides 47, top 41, bottom 47), and draw that look
/// from three lines on (`ComposerFieldSurfaceView`, `ConversationComposerBacking`); their tests read
/// every line, each edge within `steadyDrift` of its own surface's first reading, and the drawn
/// field within `steadyDrift` of the glass on its fill, side and bottom and `swapTopDrift` on its
/// top. Over a light background they keep the system's glass, judged within `lightGlassDrift`.
final class ComposerTallRimUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// How far a taller field's fill and rim may drift from the one-line field's (luma, 0-255).
    /// The regular glass's own size adaptivity moves them by up to 9 and 14 (iOS 26.5, 17 Pro Max and
    /// 16e); the bug moved them by 21 and 23 to 39.
    static let fillDrift: Double = 13
    static let rimDrift: Double = 17
    static let circleDrift: Double = 14
    /// The terminal field's drift at any height, edge by edge (`judgeSteady`). Its glass moved the
    /// rim by 7 to 14 over the demo's black backing (68 against 56 over a 27 gray, Aziz's).
    static let steadyDrift: Double = 4
    /// The conversation field's top edge between its two surfaces: the system's glass reads 41 there
    /// at one and two lines and the drawn rim 47 (iOS 26.5, over black).
    static let swapTopDrift: Double = 8
    /// The tallest conversation field that is the system's glass on iOS 26 over a dark background
    /// (`ConversationComposerBacking.steadyGlassHeight`, 64 pt; the text view read here reaches a few
    /// points past the field): two lines are 60 pt, three 80. At the largest text size one line is
    /// taller than this, so the field is drawn at every height there.
    static let glassHeight: CGFloat = 68
    /// Over a light theme the field keeps the system's glass, which there reads fill 251 and rim 254
    /// at one line and moves by up to 6 as it grows (fill 248, rims 245-249 at four to six lines,
    /// iOS 26.5): a change of 2% on a near-white field, the glass's own.
    static let lightGlassDrift: Double = 8
    /// How far the drawn field's fill may sit from the glass circle's beside it, per channel (0-255):
    /// over the bundled dark themes the look is within 3.2 of the one-line glass (iOS 26.5).
    static let glassMatch: Double = 5

    @MainActor func testTerminalComposerDark() throws { try terminal(look: "dark", appearance: .dark) }
    @MainActor func testTerminalComposerLight() throws { try terminal(look: "light", appearance: .light) }
    @MainActor func testTerminalComposerLargeText() throws {
        try terminal(look: "dark-ax3", appearance: .dark,
                     extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }
    /// A light Mac terminal theme (Solarized Light's cream behind the dock, from the in-process
    /// Mac): the field stays the system's glass, which on iOS 26 turns light there and keeps one
    /// look at every height. Drawing the dark one-line look there made a dark slab between light
    /// circles. Judged on iOS 26, where the field paints; iOS 27 always keeps the system's glass,
    /// which over this cream with the phone in dark mode is a gray that darkens as the field grows
    /// (fill 180 at one line, 122 from four on, iOS 27.2, the circles and key bar with it, the same
    /// before the field painted anything): its readings are attached, not judged.
    @MainActor func testTerminalComposerLightTheme() throws {
        try terminal(look: "light-theme", appearance: .dark,
                     extra: ["-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                             "-cmux-mobile-mock-mac-theme", "light"])
    }
    /// Dark Mac terminal themes whose background has a channel above 64: 37 of the 484 dark themes
    /// bundled with the Mac app (`Resources/ghostty/themes`), past the grays the drawn look was first
    /// measured over. On iOS 26.5 the field kept the system's glass over them, and with it the
    /// glass's height change: over Catppuccin Frappé fill 36 and rim 68-69 at one line, 40 and 73-79
    /// at three, 35 and 80 from nine on; over Tomorrow Night Blue 28 and 58, 35 and 67-71, then 28 and
    /// 69-71; over Selenized Dark 36 and 68-69, 41 and 72-78, then 35 and 79-80. Read at 1, 3, 9 and
    /// 16 lines, each edge within `steadyDrift` of the one-line field, and the field's fill within
    /// `glassMatch` of the glass circle's beside it on every channel (the drawn look matched the
    /// glass in luma only: over Solarized Dark it drew 19, 32, 36 where the glass reads 6, 35, 42).
    @MainActor func testTerminalComposerCatppuccinFrappe() throws { try darkTheme("catppuccin-frappe", background: "#303446") }
    @MainActor func testTerminalComposerTomorrowNightBlue() throws { try darkTheme("tomorrow-night-blue", background: "#002451") }
    @MainActor func testTerminalComposerSelenizedDark() throws { try darkTheme("selenized-dark", background: "#103c48") }

    @MainActor func testChiefComposerDark() throws { try conversation(surface: "chief", look: "dark", appearance: .dark) }
    /// Light appearance: Chief's background is white, where iOS 26's glass turns light and keeps
    /// one look at every height, so the field stays the system's glass (the light-theme case).
    @MainActor func testChiefComposerLight() throws { try conversation(surface: "chief", look: "light", appearance: .light) }
    /// Chief's field takes Dynamic Type (the terminal's keeps its own size): at AX3 one line is
    /// already about 68 pt tall.
    @MainActor func testChiefComposerLargeText() throws {
        try conversation(surface: "chief", look: "dark-ax3", appearance: .dark,
                         extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }
    /// New Message's message box: the same field over the sheet's background (systemBackground at
    /// the elevated level in dark appearance, 28-28-30).
    @MainActor func testNewMessageComposerDark() throws { try conversation(surface: "new-message", look: "dark", appearance: .dark) }
    @MainActor func testNewMessageComposerLight() throws { try conversation(surface: "new-message", look: "light", appearance: .light) }

    // MARK: Terminal

    /// The terminal field over a Mac terminal theme's `background` (the in-process Mac sends it), the
    /// phone in dark appearance, read at 1, 3, 9 and 16 lines.
    @MainActor
    private func darkTheme(_ look: String, background: String, extra: [String] = []) throws {
        try terminal(look: look, appearance: .dark,
                     extra: ["-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", "36x14",
                             "-cmux-mobile-mock-mac-theme", background] + extra,
                     lines: [3, 9, 16])
    }

    /// `lines`: the line counts read after one line (every count from 2 to 16, then scrolled and
    /// with the keyboard down, when nil).
    @MainActor
    private func terminal(look: String, appearance: XCUIDevice.Appearance, extra: [String] = [], lines: [Int]? = nil) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmux-scroll-edge-probe"] + extra
        app.launch()
        defer { app.terminate() }

        let field = app.textViews["terminal.composer.field"]
        let send = app.buttons["terminal.composer.send"].firstMatch
        let attach = app.buttons["terminal.composer.attach"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the composer field\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 2)
        // A draft kept from an earlier launch goes with a send.
        if let value = field.value as? String, !value.isEmpty, field.frame.height > 45 {
            send.tap()
            Thread.sleep(forTimeInterval: 1.5)
        }
        // The page's top bar: a field grown under it (the largest text size reaches it at 8 lines)
        // has its top edge under the bar's own edge, so that edge is not read.
        let back = app.buttons["Back"].firstMatch
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(!back.exists || back.frame.maxY < window.minY + window.height / 4,
                      "\(look): the page's Back button is in its top bar, \(back.frame)")
        let pageTop = back.exists ? back.frame.maxY + 24 : 0
        var readings: [Reading] = []
        func read(_ state: String) {
            let glass = Self.terminalGlass(field: field.frame, send: send.frame)
            let reading = measure(app, surface: "terminal", look: look, state: state, glass: glass,
                                  circle: attach.exists ? attach.frame : nil)
            readings.append(glass.minY >= pageTop ? reading : reading.withoutTopRim())
        }
        read("0-empty-kbd-down")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        field.typeText("line 1")
        Thread.sleep(forTimeInterval: 1.2)
        read("1-line")
        if let lines {
            var typed = 1
            for count in lines {
                field.typeText((typed + 1...count).map { "\nline \($0)" }.joined())
                typed = count
                Thread.sleep(forTimeInterval: 1.2)
                read(count == 16 ? "16-lines-max" : String(format: "%02d-lines", count))
            }
        } else {
            // Every line: the glass changed at 3 lines (84 pt) and again from 8 (196 pt on), and the
            // first test read only 2, 3, 6, 10 and 16 (Aziz, 2026-12-06: "after 7 lines").
            for count in 2...16 {
                field.typeText("\nline \(count)")
                Thread.sleep(forTimeInterval: 1.0)
                read(count == 16 ? "16-lines-max" : String(format: "%02d-lines", count))
            }
            // Scrolled inside the full field.
            field.swipeDown(velocity: .slow)
            Thread.sleep(forTimeInterval: 2)
            read("17-max-scrolled")
            for _ in 0..<3 where app.keyboards.firstMatch.exists {
                app.descendants(matching: .any)["terminal.key.keyboard"].firstMatch.tap()
                _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
            }
            Thread.sleep(forTimeInterval: 1.5)
            read("18-max-kbd-down")
        }
        // Leave no draft for the next launch.
        send.tap()
        Thread.sleep(forTimeInterval: 1)
        // iOS 26: the field draws one look at every height. iOS 27 keeps the system's glass: its
        // fill, sides and bottom stay put, while its top highlight follows the shape (114 at one
        // line, 132 at four, 88 from eight on, iOS 27.2, the same with or without the bottom
        // edge's shelf). So on 27 the field is judged as Chief's is, without its top edge.
        if #available(iOS 27.0, *) {
            if look == "light-theme" {
                throw XCTSkip("iOS 27 keeps the system's glass over a light theme; its readings are attached (testTerminalComposerLightTheme)")
            }
            judge(readings.map { $0.withoutTopRim() }, surface: "terminal", look: look)
        } else {
            judgeSteady(readings, surface: "terminal", look: look,
                        drift: look == "light-theme" ? Self.lightGlassDrift : Self.steadyDrift)
            // Over a colored dark theme the drawn field has the glass's colors: the circle beside it
            // is the system's glass at one size.
            if lines != nil {
                for reading in readings {
                    guard let circle = reading.circleFillRGB, reading.fillRGB.count == 3 else { continue }
                    for channel in 0..<3 {
                        XCTAssertLessThanOrEqual(abs(reading.fillRGB[channel] - circle[channel]), Self.glassMatch,
                                                 "\(look) \(reading.state): the field's fill \(reading.fillRGB) against the glass circle's \(circle)")
                    }
                }
            }
            // Over a light theme the field is the light glass at every height, never the dark look
            // drawn for dark themes (a dark slab between light circles).
            if look == "light-theme" {
                for reading in readings {
                    XCTAssertGreaterThanOrEqual(reading.fill, 200, "\(look) \(reading.state): over the light theme the field is the light glass, fill \(Int(reading.fill))")
                }
            }
        }
    }

    /// The field's glass: from 14 pt left of the text view to 6 pt right of the send circle
    /// (`TerminalComposer.fieldContainer`), the text view's height.
    private static func terminalGlass(field: CGRect, send: CGRect) -> CGRect {
        CGRect(x: field.minX - 14, y: field.minY, width: send.maxX + 6 - (field.minX - 14), height: field.height)
    }

    // MARK: Chief and New Message

    /// Chief's message box (`chief-open`) or New Message's (`new-message-many`, from the Chief tab's
    /// "…" menu): one field, `ConversationComposerView`, over the conversation's background.
    @MainActor
    private func conversation(surface: String, look: String, appearance: XCUIDevice.Appearance, extra: [String] = []) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let newMessage = surface == "new-message"
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", appearance == .light ? "light" : "dark",
                                "-cmux-mobile-demo", newMessage ? "new-message-many" : "chief-open",
                                "-cmux-scroll-edge-probe"] + extra
        app.launch()
        defer { app.terminate() }

        let field: XCUIElement
        let plus: XCUIElement
        if newMessage {
            app.passFirstRunSetup(appearTimeout: 6)
            XCTAssertTrue(app.openNewMessageFromChief(), "\(surface) \(look): New Message from the Chief tab's menu\n\(app.debugDescription)")
            field = app.inNewMessage(.textView, "conversation.composer.text")
            plus = app.inNewMessage(.button, "conversation.composer.plus")
        } else {
            field = app.textViews["conversation.composer.text"]
            plus = app.buttons["conversation.composer.plus"].firstMatch
        }
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(surface) \(look): the message box\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 3)
        // The page's top bar: a field grown under it has its top edge under the bar's own edge, so
        // that edge is not read.
        let header = newMessage ? app.textFields["conversation.compose.to"] : app.buttons["conversation.header.trailing"].firstMatch
        let pageTop = header.exists ? header.frame.maxY + 24 : 0
        let lightBacking = appearance == .light
        var readings: [Reading] = []
        func read(_ state: String) {
            // The field's glass starts 16 pt left of the text view (ConversationComposerView's
            // `fieldTextInset`) and has the text view's height; its right edge is read from the row.
            let frame = field.frame
            let glass = CGRect(x: frame.minX - 16, y: frame.minY, width: frame.width + 32, height: frame.height)
            // The text view reaches past the field's bottom by the font's negative leading
            // (`ConversationComposerView`'s `lineSlack`: 3.25 pt at the largest text size, iOS 26.5,
            // where the rim was read 0), so the bottom rim is looked for 8 pt up.
            // New Message's list scrolls under the message bar, so a row just outside the field's edge
            // can be brighter than its rim (a top rim of 79 at 15 lines): there every rim is read from the
            // edge inward.
            let reading = measure(app, surface: surface, look: look, state: state, glass: glass,
                                  circle: plus.exists ? plus.frame : nil, readsRight: false,
                                  lightBacking: lightBacking || newMessage, bottomReach: 8)
            readings.append(glass.minY >= pageTop ? reading : reading.withoutTopRim())
        }
        read("0-empty-kbd-down")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(surface) \(look): the keyboard comes up")
        if let value = field.value as? String, !value.isEmpty, field.frame.height > 45 {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
        }
        field.typeText("line 1")
        Thread.sleep(forTimeInterval: 1.2)
        read("1-line")
        // Every line: iOS 26's glass changed at 3 lines (81 pt) and again from about 9 (Chief, iOS 26.5:
        // fill 19 and rim 46-47 at one line, 28 and 58-60 at three, 16 and 54-55 from nine on).
        for count in 2...16 {
            field.typeText("\nline \(count)")
            Thread.sleep(forTimeInterval: 1.0)
            read(count == 16 ? "16-lines-max" : String(format: "%02d-lines", count))
        }
        // Scrolled inside the full field: a short press, then a slow drag down within it (a swipe on
        // the field puts the keyboard down, as in Messages).
        let start = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.05, thenDragTo: field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        Thread.sleep(forTimeInterval: 1.5)
        read(app.keyboards.firstMatch.exists ? "17-max-scrolled" : "17-max-scrolled-kbd-down")
        if app.keyboards.firstMatch.exists {
            field.swipeDown(velocity: .slow)
            _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
            Thread.sleep(forTimeInterval: 1.5)
            read("18-max-kbd-down")
        }
        // iOS 26: over a dark background the field is the system's glass up to two lines and draws
        // the one-line look from three (`ComposerFieldSurfaceView`); over a light one it keeps the
        // system's glass, which barely moves there. iOS 27 keeps the system's glass: its fill and rim
        // stay near the one-line field's.
        if #available(iOS 27.0, *) {
            judge(readings, surface: surface, look: look)
        } else {
            // The "+" beside the field is real glass at 40 pt; New Message's list runs under it, so it
            // takes the rows' light (rim 63 at one line, 57-60 after): judged as the glass's own.
            if lightBacking {
                judgeSteady(readings, surface: surface, look: look, drift: Self.lightGlassDrift, circleDrift: newMessage ? Self.circleDrift : nil)
            } else {
                judgeTwoSurfaces(readings, surface: surface, look: look, circleDrift: newMessage ? Self.circleDrift : nil)
            }
            if lightBacking {
                for reading in readings {
                    XCTAssertGreaterThanOrEqual(reading.fill, 200, "\(surface) \(look) \(reading.state): over the light background the field is the light glass, fill \(Int(reading.fill))")
                }
            }
        }
        // Leave no draft behind (the keyboard is down: focus the field first).
        if let value = field.value as? String, !value.isEmpty {
            field.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 5) {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count + 2))
            }
        }
    }

    // MARK: Reading the glass

    private struct Reading {
        let state: String
        let height: CGFloat
        let fill: Double
        let rims: [String: Double]
        let circleFill: Double?
        let circleRim: Double?
        /// The field's and the circle's fill, red, green and blue (0-255).
        var fillRGB: [Double] = []
        var circleFillRGB: [Double]?

        /// This reading without its top edge (under the page's top bar).
        func withoutTopRim() -> Reading {
            Reading(state: state, height: height, fill: fill, rims: rims.filter { $0.key != "top" },
                    circleFill: circleFill, circleRim: circleRim, fillRGB: fillRGB, circleFillRGB: circleFillRGB)
        }
    }

    /// The terminal field's every state against the one-line field, edge by edge, within
    /// `steadyDrift`: it draws one look at every height (`ComposerFieldSurface`).
    private func judgeSteady(_ readings: [Reading], surface: String, look: String, drift: Double = ComposerTallRimUITests.steadyDrift,
                             circleDrift: Double? = nil) {
        guard let one = readings.first(where: { $0.state == "1-line" }) else {
            XCTFail("\(surface) \(look): no one-line reading")
            return
        }
        for reading in readings where reading.state != one.state {
            let place = "\(surface) \(look) \(reading.state) (\(Int(reading.height)) pt)"
            XCTAssertLessThanOrEqual(abs(reading.fill - one.fill), drift,
                                     "\(place): the field's fill \(Int(reading.fill)) against \(Int(one.fill)) at one line")
            for (edge, rim) in reading.rims {
                let base = one.rims[edge] ?? 0
                XCTAssertLessThanOrEqual(abs(rim - base), drift,
                                         "\(place): the \(edge) rim \(Int(rim)) against \(Int(base)) at one line")
            }
            if let rim = reading.circleRim, let base = one.circleRim {
                XCTAssertLessThanOrEqual(abs(rim - base), circleDrift ?? drift,
                                         "\(place): the circle beside the field, rim \(Int(rim)) against \(Int(base)) at one line")
            }
        }
    }

    /// The conversation's field over a dark background on iOS 26: the system's glass up to two lines,
    /// its own drawn surface from three. Each state within `steadyDrift` of the first state of its own
    /// surface, edge by edge, and the first drawn state against the one-line glass: fill, side and
    /// bottom within `steadyDrift`, the top edge within `swapTopDrift`.
    private func judgeTwoSurfaces(_ readings: [Reading], surface: String, look: String, circleDrift: Double? = nil) {
        guard let one = readings.first(where: { $0.state == "1-line" }) else {
            XCTFail("\(surface) \(look): no one-line reading")
            return
        }
        guard one.height <= Self.glassHeight else {
            // One line is already past the glass's steady height: one drawn surface throughout.
            judgeSteady(readings, surface: surface, look: look, circleDrift: circleDrift)
            return
        }
        let glass = readings.filter { $0.height <= Self.glassHeight }, drawn = readings.filter { $0.height > Self.glassHeight }
        judgeSteady(glass, surface: surface, look: look, circleDrift: circleDrift)
        guard let first = drawn.first else {
            XCTFail("\(surface) \(look): no reading of a draft taller than two lines")
            return
        }
        let place = "\(surface) \(look) \(first.state) (\(Int(first.height)) pt), the drawn field against the one-line glass"
        XCTAssertLessThanOrEqual(abs(first.fill - one.fill), Self.steadyDrift, "\(place): fill \(Int(first.fill)) against \(Int(one.fill))")
        for (edge, rim) in first.rims {
            let base = one.rims[edge] ?? 0
            XCTAssertLessThanOrEqual(abs(rim - base), edge == "top" ? Self.swapTopDrift : Self.steadyDrift,
                                     "\(place): the \(edge) rim \(Int(rim)) against \(Int(base))")
        }
        for reading in drawn.dropFirst() {
            let place = "\(surface) \(look) \(reading.state) (\(Int(reading.height)) pt)"
            XCTAssertLessThanOrEqual(abs(reading.fill - first.fill), Self.steadyDrift,
                                     "\(place): the field's fill \(Int(reading.fill)) against \(Int(first.fill)) at \(first.state)")
            for (edge, rim) in reading.rims {
                let base = first.rims[edge] ?? rim
                XCTAssertLessThanOrEqual(abs(rim - base), Self.steadyDrift,
                                         "\(place): the \(edge) rim \(Int(rim)) against \(Int(base)) at \(first.state)")
            }
            if let rim = reading.circleRim, let base = one.circleRim {
                XCTAssertLessThanOrEqual(abs(rim - base), circleDrift ?? Self.steadyDrift,
                                         "\(place): the circle beside the field, rim \(Int(rim)) against \(Int(base)) at one line")
            }
        }
    }

    /// The tallest states against the one-line field: fill and every rim within their drift.
    private func judge(_ readings: [Reading], surface: String, look: String) {
        guard let one = readings.first(where: { $0.state == "1-line" }) else {
            XCTFail("\(surface) \(look): no one-line reading")
            return
        }
        for reading in readings where reading.height > one.height + 10 {
            XCTAssertLessThanOrEqual(abs(reading.fill - one.fill), Self.fillDrift,
                                     "\(surface) \(look) \(reading.state) (\(Int(reading.height)) pt): the field's fill \(Int(reading.fill)) against \(Int(one.fill)) at one line")
            // Against the one-line field's brightest rim, the glass's rim level: its top edge reads a
            // few levels dimmer than its sides at one line (41 against 47 on Chief's field), so each
            // edge against its own one-line value would flag the regular glass's own size adaptivity.
            let base = one.rims.values.max() ?? 0
            for (edge, rim) in reading.rims {
                XCTAssertLessThanOrEqual(rim - base, Self.rimDrift,
                                         "\(surface) \(look) \(reading.state) (\(Int(reading.height)) pt): the \(edge) rim \(Int(rim)) against \(Int(base)) at one line")
            }
            if let rim = reading.circleRim, let base = one.circleRim {
                XCTAssertLessThanOrEqual(rim - base, Self.circleDrift,
                                         "\(surface) \(look) \(reading.state): the circle beside the field, rim \(Int(rim)) against \(Int(base)) at one line")
            }
        }
    }

    @MainActor
    private func measure(_ app: XCUIApplication, surface: String, look: String, state: String, glass: CGRect,
                         circle: CGRect?, readsRight: Bool = true, lightBacking: Bool = false,
                         bottomReach: CGFloat = 3) -> Reading {
        let screen = app.screenshot()
        let shot = XCTAttachment(screenshot: screen)
        shot.name = "\(surface)-\(look)-\(state)"
        shot.lifetime = .keepAlways
        add(shot)
        let window = app.windows.firstMatch.frame
        guard let pixels = Pixels(screen.image), window.width > 0 else {
            XCTFail("\(surface) \(look) \(state): no pixels")
            return Reading(state: state, height: glass.height, fill: 0, rims: [:], circleFill: nil, circleRim: nil)
        }
        let scale = Double(pixels.width) / window.width
        func luma(_ x: CGFloat, _ y: CGFloat) -> Double { pixels.luma(Int(Double(x) * scale), Int(Double(y) * scale)) }
        // The rim: the brightest point from 2 pt outside the edge to 3 pt inside it, a pixel at a time.
        // Over a light theme the backing outside the edge (Solarized Light's cream, 246; Chief's white)
        // is about as bright as the light glass's rim, so there it is read from the edge inward
        // (`lightBacking`, also New Message's, whose list runs outside the field).
        let outside: CGFloat = look == "light-theme" || lightBacking ? 0 : -2
        func rim(from x: CGFloat, _ y: CGFloat, dx: CGFloat, dy: CGFloat, reach: CGFloat = 3) -> Double {
            let step = 1 / CGFloat(scale)
            return stride(from: outside, through: reach, by: step).map { luma(x + dx * $0, y + dy * $0) }.max() ?? 0
        }
        let midY = glass.midY
        // Right of the short draft lines and left of the send circle.
        let topX = glass.minX + glass.width * 0.62
        let fill = luma(glass.minX + 8, midY)
        var rims = ["left": rim(from: glass.minX, midY, dx: 1, dy: 0),
                    "top": rim(from: topX, glass.minY, dx: 0, dy: 1),
                    "bottom": rim(from: topX, glass.maxY, dx: 0, dy: -1, reach: bottomReach)]
        if readsRight { rims["right"] = rim(from: glass.maxX, midY, dx: -1, dy: 0) }
        var circleFill: Double?
        var circleRim: Double?
        if let circle, circle.width > 0 {
            circleFill = luma(circle.minX + 6, circle.midY)
            circleRim = rim(from: circle.minX, circle.midY, dx: 1, dy: 0)
        }
        func rgb(_ x: CGFloat, _ y: CGFloat) -> String {
            pixels.rgb(Int(Double(x) * scale), Int(Double(y) * scale)).map(String.init).joined(separator: "/")
        }
        let note = XCTAttachment(string: String(
            format: "%@ %@ %@ glass=%@ height=%.0f fill=%.0f rims=%@ circle=%@ fill=%@ rim=%@ fillRGB=%@ circleRGB=%@",
            surface, look, state, "\(glass)", glass.height, fill,
            rims.sorted { $0.key < $1.key }.map { "\($0.key):\(Int($0.value))" }.joined(separator: ","),
            "\(circle ?? .zero)", circleFill.map { "\(Int($0))" } ?? "-", circleRim.map { "\(Int($0))" } ?? "-",
            rgb(glass.minX + 8, midY), circle.map { rgb($0.minX + 6, $0.midY) } ?? "-"))
        note.name = "\(surface)-\(look)-\(state)-numbers"
        note.lifetime = .keepAlways
        add(note)
        let probe = app.descendants(matching: .any)["scroll.edge.probe"]
        if probe.exists, let report = probe.value as? String {
            let edges = XCTAttachment(string: report)
            edges.name = "\(surface)-\(look)-\(state)-edges"
            edges.lifetime = .keepAlways
            add(edges)
        }
        let rgbAt = { (x: CGFloat, y: CGFloat) in pixels.rgb(Int(Double(x) * scale), Int(Double(y) * scale)).map(Double.init) }
        return Reading(state: state, height: glass.height, fill: fill, rims: rims, circleFill: circleFill, circleRim: circleRim,
                       fillRGB: rgbAt(glass.minX + 8, midY), circleFillRGB: circle.map { rgbAt($0.minX + 6, $0.midY) })
    }
}

/// A screenshot's RGBA bytes, for Rec. 709 lumas (0-255).
private struct Pixels {
    let width: Int
    let height: Int
    private let data: [UInt8]

    init?(_ image: UIImage) {
        guard let cg = image.cgImage else { return nil }
        width = cg.width
        height = cg.height
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        guard drawn else { return nil }
        data = bytes
    }

    func luma(_ x: Int, _ y: Int) -> Double {
        let x = min(max(x, 0), width - 1), y = min(max(y, 0), height - 1)
        let i = (y * width + x) * 4
        return 0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])
    }

    /// The pixel's red, green and blue (0-255).
    func rgb(_ x: Int, _ y: Int) -> [UInt8] {
        let x = min(max(x, 0), width - 1), y = min(max(y, 0), height - 1)
        let i = (y * width + x) * 4
        return [data[i], data[i + 1], data[i + 2]]
    }
}
