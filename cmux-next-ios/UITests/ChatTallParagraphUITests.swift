import XCTest

/// An answer that is one very long paragraph is drawn to its end.
///
/// One paragraph of about 4,000 words ended in a screen of blank chat: its row was some 1,000 pt
/// taller than the text its label drew (the font's leading, counted under every line and never
/// drawn), half of it blank above the text and half below (fleet pair, 2026-12-11). The row now
/// hugs its text (`ChatNativeLayout.measureRun`). This opens the stress chat on an answer of N
/// words and looks at the pixels: at the paragraph's end, a few screens up and a long way up
/// there is text on screen.
final class ChatTallParagraphUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    private func launch(_ environment: [String: String], dark: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_SCREEN"] = "chat"
        app.launchEnvironment["CMUX_MOBILE_LIST_COUNT"] = "2"
        app.launchEnvironment["CMUX_MOBILE_LIST_PASSES"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_SETTLE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_LEAVE_NEWEST"] = "0"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"]
        app.launch()
        return app
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the screen settles")], timeout: seconds)
    }

    /// The share of the screen's middle band (20% to 60% of its height, clear of the bars, the
    /// composer and the scroll indicator) that is not the background: text, when the band is
    /// inside a paragraph. A blank band is 0.
    @MainActor
    private func ink(_ app: XCUIApplication, _ name: String) -> Double {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let image = shot.image.cgImage else { return -1 }
        let band = CGRect(x: Int(Double(image.width) * 0.08), y: Int(Double(image.height) * 0.20),
                          width: Int(Double(image.width) * 0.84), height: Int(Double(image.height) * 0.40))
        guard let crop = image.cropping(to: band) else { return -1 }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return -1 }
        var counts = [Int](repeating: 0, count: 256)
        var lights: [UInt8] = []
        lights.reserveCapacity(width * height / 4)
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let at = (y * width + x) * 4
                let light = UInt8((Int(pixels[at]) * 3 + Int(pixels[at + 1]) * 6 + Int(pixels[at + 2])) / 10)
                counts[Int(light)] += 1
                lights.append(light)
            }
        }
        let background = counts.indices.max { counts[$0] < counts[$1] } ?? 0
        let inked = lights.reduce(0) { $0 + (abs(Int($1) - background) > 40 ? 1 : 0) }
        let share = lights.isEmpty ? -1 : Double(inked) / Double(lights.count)
        print("CMUX_TALL_PARAGRAPH \(name): ink \(String(format: "%.4f", share)) of the middle band (background \(background))")
        return share
    }

    /// Opens the chat on an answer of `words` words in one paragraph and checks text shows at its
    /// end, a few screens up, and after a long way up.
    @MainActor
    private func check(words: Int, dark: Bool) {
        let look = dark ? "dark" : "light"
        let app = launch(["CMUX_MOBILE_LIST_TALL_PARAGRAPH": "\(words)"], dark: dark)
        defer { app.terminate() }
        // The paragraph is in the chat with all of its text (its last word is "tallend<words>").
        let paragraph = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "tallend\(words)")).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 90), "the chat holds the \(words)-word paragraph")
        pause(3)
        var shares: [String: Double] = [:]
        shares["end"] = ink(app, "tall-paragraph-\(words)-\(look)-1-end")
        for _ in 0..<3 { app.swipeDown(); pause(1) }
        pause(2)
        shares["up3"] = ink(app, "tall-paragraph-\(words)-\(look)-2-up-3-swipes")
        for _ in 0..<6 { app.swipeDown(velocity: .fast); pause(1) }
        pause(2)
        shares["up9"] = ink(app, "tall-paragraph-\(words)-\(look)-3-up-9-swipes")
        print("CMUX_TALL_PARAGRAPH \(words) words \(look): \(shares.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.4f", $0.value))" }.joined(separator: " "))")
        // Text covers about a tenth of a paragraph's area; a blank stretch is 0.
        XCTAssertGreaterThan(shares["end"] ?? 0, 0.02, "\(words) words, \(look): the end of the paragraph is drawn")
        XCTAssertGreaterThan(shares["up3"] ?? 0, 0.02, "\(words) words, \(look): the paragraph is drawn three swipes up")
        XCTAssertGreaterThan(shares["up9"] ?? 0, 0.02, "\(words) words, \(look): the paragraph is drawn nine swipes up")
        XCTAssertEqual(app.state, .runningForeground, "no crash")
    }

    @MainActor func testAParagraphOf2000WordsIsDrawnLight() { check(words: 2_000, dark: false) }
    @MainActor func testAParagraphOf2000WordsIsDrawnDark() { check(words: 2_000, dark: true) }
    @MainActor func testAParagraphOf4000WordsIsDrawnLight() { check(words: 4_000, dark: false) }
    @MainActor func testAParagraphOf4000WordsIsDrawnDark() { check(words: 4_000, dark: true) }
    @MainActor func testAParagraphOf6000WordsIsDrawnLight() { check(words: 6_000, dark: false) }
    @MainActor func testAParagraphOf6000WordsIsDrawnDark() { check(words: 6_000, dark: true) }

    /// A code block of 2,000 lines (about 38,000 pt of code in the card): the card shows its code,
    /// capped and after Show all.
    @MainActor
    func testVeryLongCodeIsDrawn() {
        let app = launch(["CMUX_MOBILE_LIST_TALL_CODE": "2000"], dark: true)
        defer { app.terminate() }
        let showAll = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Show", " lines")).firstMatch
        XCTAssertTrue(showAll.waitForExistence(timeout: 90), "the chat holds the capped code card\n\(app.debugDescription)")
        pause(3)
        let capped = ink(app, "tall-code-2000-dark-1-capped")
        XCTAssertGreaterThan(capped, 0.02, "the capped card shows its code")
        showAll.tap()
        pause(4)
        let open = ink(app, "tall-code-2000-dark-2-open")
        XCTAssertGreaterThan(open, 0.02, "the opened card shows its code")
        for _ in 0..<4 { app.swipeUp(velocity: .fast); pause(1) }
        pause(2)
        let further = ink(app, "tall-code-2000-dark-3-further")
        XCTAssertGreaterThan(further, 0.02, "the opened card shows its code further down")
        XCTAssertEqual(app.state, .runningForeground, "no crash")
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }
}
