import UIKit
import XCTest

/// Settings > Appearance's Light / Dark / System cards in every style of the DEV switch
/// `settings.appearanceCards` (I39, Aziz 2026-12-03: "they copy Claude verbatim. Come up with several
/// options ... unique to us"). For each style, in the real Settings screen on mock data: Light chosen on
/// a light phone, Dark on a dark phone, System on each, and the same at the largest accessibility text
/// size; the chosen card carries the selected trait. `testSelectingCards` taps through the cards of each
/// style and marks `APPEARANCECARDS clip=STYLE event=start|end t=EPOCH` (printed and attached), so a
/// `video` run's recording cuts into one clip per style
/// (`cmux-next-ios-sim.sh test ui=AppearanceCardsUITests video`).
final class AppearanceCardsUITests: XCTestCase {
    private static let styles = ["current", "prompt", "workspace", "chevron", "type", "glass"]
    private static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUp() { continueAfterFailure = true }

    @MainActor
    private func launch(style: String, selection: String, look: XCUIDevice.Appearance, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", selection,
                                "-devswitch.settings.appearanceCards", style,
                                // Settings, scrolled to the Appearance section (DemoDriver).
                                "-cmux-mobile-demo", "settings-middle"] + extra
        app.launch()
        app.passFirstRunSetup(appearTimeout: 1)
        return app
    }

    /// The style's cards, on screen and settled; nil (with a failure) when they never show.
    @MainActor
    private func cards(_ app: XCUIApplication, style: String) -> XCUIElement? {
        let cards = app.descendants(matching: .any)["settings.appearance.cards.\(style)"].firstMatch
        guard cards.waitForExistence(timeout: 30) else {
            XCTFail("\(style): no cards\n\(app.debugDescription)")
            return nil
        }
        let light = app.buttons["settings.appearance.card.light"]
        let deadline = Date().addingTimeInterval(10)
        while !light.isHittable, Date() < deadline { Self.pause(0.3) }
        // The demo's scroll and the cards' own drawing have no signal to wait on.
        Self.pause(1.5)
        return cards
    }

    // Each style is its own test, so a launch that loses XCTest's connection (seen once on a fleet
    // 16e, 2026-12-04) costs that style's captures, not every later one.
    @MainActor func testCaptureCurrent() { capture("current") }
    @MainActor func testCapturePrompt() { capture("prompt") }
    @MainActor func testCaptureWorkspace() { capture("workspace") }
    @MainActor func testCaptureChevron() { capture("chevron") }
    @MainActor func testCaptureType() { capture("type") }
    @MainActor func testCaptureGlass() { capture("glass") }

    /// One style: each look chosen, at the default and the largest text size, in light and dark.
    @MainActor
    private func capture(_ style: String) {
        let cases: [(selection: String, look: XCUIDevice.Appearance, extra: [String], name: String)] = [
            ("light", .light, [], "light"),
            ("dark", .dark, [], "dark"),
            ("system", .light, [], "system-on-light"),
            ("system", .dark, [], "system-on-dark"),
            ("light", .light, Self.largestText, "ax-light"),
            ("dark", .dark, Self.largestText, "ax-dark"),
        ]
        for item in cases {
            let app = launch(style: style, selection: item.selection, look: item.look, extra: item.extra)
            guard let cards = cards(app, style: style) else { app.terminate(); continue }
            for mode in ["light", "dark", "system"] {
                let card = app.buttons["settings.appearance.card.\(mode)"]
                XCTAssertTrue(card.exists, "\(style) \(item.name): no \(mode) card")
                XCTAssertEqual(card.isSelected, mode == item.selection, "\(style) \(item.name): \(mode) card's selected trait")
            }
            attach(cards, in: app, name: "cards~\(style)~\(item.name)")
            app.terminate()
        }
    }

    /// Each style, one clip: Light chosen on a dark phone, then Dark, System and Light again, each tap
    /// moving the selection and the app's look with it.
    @MainActor
    func testSelectingCards() {
        for style in Self.styles {
            let app = launch(style: style, selection: "light", look: .dark)
            guard cards(app, style: style) != nil else { app.terminate(); continue }
            mark(style, "start")
            Self.pause(0.8)
            for mode in ["dark", "system", "light"] {
                let card = app.buttons["settings.appearance.card.\(mode)"]
                card.tap()
                Self.pause(1.4)
                XCTAssertTrue(card.isSelected, "\(style): \(mode) is selected after its tap")
            }
            mark(style, "end")
            app.terminate()
        }
    }

    /// A clip's edge: printed, and kept as a `clip~STYLE~EVENT` attachment, whose timestamp the
    /// exported attachments' manifest carries when the run's console log is not in the evidence.
    @MainActor
    private func mark(_ style: String, _ event: String) {
        let line = "APPEARANCECARDS clip=\(style) event=\(event) t=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        let note = XCTAttachment(string: line)
        note.name = "clip~\(style)~\(event)"
        note.lifetime = .keepAlways
        add(note)
    }

    /// The whole screen, and the cards' row cropped from the same frame (the selection ring included).
    @MainActor
    private func attach(_ cards: XCUIElement, in app: XCUIApplication, name: String) {
        let screen = XCUIScreen.main.screenshot()
        let full = XCTAttachment(screenshot: screen)
        full.name = "\(name)~screen"
        full.lifetime = .keepAlways
        add(full)
        guard let whole = screen.image.cgImage else { return }
        // Pixels per point: the shot's width over the app window's (the whole screen, in points).
        let scale = CGFloat(whole.width) / max(app.windows.firstMatch.frame.width, 1)
        let frame = cards.frame.insetBy(dx: -12, dy: -12)
        let pixels = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale)
        guard let cropped = whole.cropping(to: pixels.integral) else { return }
        let crop = XCTAttachment(image: UIImage(cgImage: cropped, scale: scale, orientation: .up))
        crop.name = "\(name)~crop"
        crop.lifetime = .keepAlways
        add(crop)
    }

    private static func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }
}
