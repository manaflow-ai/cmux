import UIKit
import XCTest

/// T129 (Aziz, 2026-12-19, a screenshot of the Chief tab with the keyboard up and the composer
/// empty): a thin grey scroll bar ran down the right edge of the "Message Chief" field. No composer
/// shows a scroll indicator, empty or full (`ComposerScrollingTextView`).
///
/// With the real keyboard, in light and dark: Chief's composer focused and empty, then twenty lines
/// typed (past the tallest field above the keyboard, so the draft scrolls inside it) and scrolled
/// back by a finger; the agent chat's composer the same. Every few frames while the field takes focus and after each line, the text view's trailing strip, where
/// UIKit draws the vertical indicator, must hold no bar (`indicatorRows`). The frames are
/// attachments (`no-scroll-indicator~~<surface>-<look>~~<state>`): the PR's before and after.
/// The kit tests (`ChiefComposerNoScrollIndicatorTests` and its siblings) read the switches themselves.
final class ComposerNoScrollIndicatorUITests: XCTestCase {
    typealias C = UIStateCaptureCase
    typealias Look = UIStateCaptureCase.Look

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testChiefComposerShowsNoIndicatorLight() throws { try chief(.light) }
    @MainActor func testChiefComposerShowsNoIndicatorDark() throws { try chief(.dark) }
    /// The Medium text size, where the empty field measured 0.8 pt taller than its view and the bar showed.
    @MainActor func testChiefComposerAtMediumTextShowsNoIndicatorLight() throws { try chief(.light, medium: true) }
    @MainActor func testChiefComposerAtMediumTextShowsNoIndicatorDark() throws { try chief(.dark, medium: true) }
    @MainActor func testAgentChatComposerShowsNoIndicatorLight() throws { try agentChat(.light) }
    @MainActor func testAgentChatComposerShowsNoIndicatorDark() throws { try agentChat(.dark) }

    // MARK: Flows

    @MainActor
    private func chief(_ look: Look, medium: Bool = false) throws {
        let name = "chief-\(medium ? "medium-" : "")\(look.rawValue)"
        let app = launch(look, demo: "chief-open", extra: medium ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM"] : [])
        defer { app.terminate() }
        let field = app.textViews["conversation.composer.text"]
        try require(field.waitForExistence(timeout: 30), "Chief's composer", app, name)
        try require(C.showKeyboard(app, field: field, "Chief composer") == nil, "the keyboard", app, name)
        try check(app, field, name)
    }

    @MainActor
    private func agentChat(_ look: Look) throws {
        let name = "agent-chat-\(look.rawValue)"
        let app = launch(look, demo: "kbd-chat")
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        try require(field.waitForExistence(timeout: 10), "the agent chat's composer", app, name)
        if !app.keyboards.firstMatch.exists { field.tap() }
        try require(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard", app, name)
        try check(app, field, name)
    }

    @MainActor
    private func launch(_ look: Look, demo: String, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", demo] + extra
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        return app
    }

    /// The focused empty field over its first second (UIKit's indicator fades out after a moment),
    /// then twenty lines typed, one Return at a time (ten still fit Chief's field over the keyboard
    /// on an iPhone 17 Pro).
    @MainActor
    private func check(_ app: XCUIApplication, _ field: XCUIElement, _ name: String) throws {
        for frame in 0..<5 {
            expectNoBar(app, field, "\(name) focused empty, frame \(frame)", keepAs: frame == 0 ? "focused-empty" : nil, name: name)
            usleep(200_000)
        }
        for line in 1...20 {
            field.typeText(line == 1 ? "line \(line)" : "\nline \(line)")
            expectNoBar(app, field, "\(name) after line \(line)", keepAs: line == 20 ? "long-draft" : nil, name: name)
        }
        // A finger scrolls the long draft back toward its top. UIKit draws a vertical indicator only
        // while a view scrolls and for a moment after, so this is the frame where one would show.
        let from = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let to = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
        expectNoBar(app, field, "\(name) scrolled by a finger", keepAs: "long-draft-scrolled", name: name)
    }

    // MARK: The bar

    /// No vertical bar in the field's trailing 7 pt: fewer than a third of the strip's rows differ
    /// from the strip's own background. UIKit's indicator is a 3 pt rounded bar inset 3 pt from the
    /// trailing edge, as tall as the field for a draft that barely overflows.
    @MainActor
    private func expectNoBar(_ app: XCUIApplication, _ field: XCUIElement, _ what: String, keepAs: String?, name: String) {
        let shot = XCUIScreen.main.screenshot()
        let frame = field.frame
        let (rows, of) = Self.indicatorRows(shot, strip: CGRect(x: frame.maxX - 7, y: frame.minY + 4, width: 7, height: frame.height - 8),
                                            appWidth: app.frame.width)
        if let keepAs { keep(shot, "\(name)~~\(keepAs)") }
        if of > 0, rows * 3 >= of {
            keep(shot, "\(name)~~bar-\(what.replacingOccurrences(of: " ", with: "-"))")
            XCTFail("\(what): a scroll bar in the field's trailing strip (\(rows) of \(of) rows inked, field \(frame))")
        }
    }

    /// Rows of `strip` (points) whose pixels differ from the strip's median by more than a faint
    /// indicator does (a 0.35-alpha grey bar moves luma by about 40 on either fill).
    static func indicatorRows(_ shot: XCUIScreenshot, strip: CGRect, appWidth: CGFloat) -> (Int, Int) {
        guard let cg = shot.image.cgImage else { return (0, 0) }
        let scale = CGFloat(cg.width) / appWidth
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return (0, 0) }
        func luma(_ x: Int, _ y: Int) -> Double {
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2])
        }
        let left = Int(strip.minX * scale), right = Int(strip.maxX * scale)
        let top = Int(strip.minY * scale), bottom = Int(strip.maxY * scale)
        guard right > left, bottom > top else { return (0, 0) }
        var samples: [Double] = []
        for y in stride(from: top, to: bottom, by: 2) { for x in left..<right { samples.append(luma(x, y)) } }
        let background = samples.sorted()[samples.count / 2]
        var inked = 0, rows = 0
        for y in stride(from: top, to: bottom, by: 1) {
            rows += 1
            if (left..<right).contains(where: { abs(luma($0, y) - background) > 18 }) { inked += 1 }
        }
        return (inked, rows)
    }

    // MARK: Helpers

    @MainActor
    private func keep(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "no-scroll-indicator~~\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func require(_ ok: Bool, _ what: String, _ app: XCUIApplication, _ name: String) throws {
        guard !ok else { return }
        keep(XCUIScreen.main.screenshot(), "\(name)~~miss-\(what.replacingOccurrences(of: " ", with: "-"))")
        throw Miss(what: what)
    }

    struct Miss: LocalizedError {
        let what: String
        var errorDescription: String? { "missing: \(what)" }
    }
}
