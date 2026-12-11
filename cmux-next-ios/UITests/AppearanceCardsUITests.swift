import UIKit
import XCTest

/// Settings > Appearance's Light / Dark / System cards (I39, Aziz picked "Workspace" on 2026-12-04: each
/// card a cmux window on the Mac, the chosen one the key window). In the real Settings screen on mock
/// data: Light chosen on a light phone, Dark on a dark phone, System on each, and the same at the largest
/// accessibility text size; the chosen card carries the selected trait. `testSelectingCards` taps through
/// the cards on a dark phone and marks `APPEARANCECARDS clip=workspace event=start|end t=EPOCH` (printed
/// and attached), so a `video` run's recording cuts into one clip
/// (`cmux-next-ios-sim.sh test ui=AppearanceCardsUITests video`).
final class AppearanceCardsUITests: XCTestCase {
    private static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUp() { continueAfterFailure = true }

    @MainActor
    private func launch(selection: String, look: XCUIDevice.Appearance, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", selection,
                                // Settings, scrolled to the Appearance section (DemoDriver).
                                "-cmux-mobile-demo", "settings-middle"] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup(appearTimeout: 1)
        return app
    }

    /// The cards, on screen and settled; nil (with a failure) when they never show.
    @MainActor
    private func cards(_ app: XCUIApplication) -> XCUIElement? {
        let cards = app.descendants(matching: .any)["settings.appearance.cards"].firstMatch
        guard cards.waitForExistence(timeout: 30) else {
            XCTFail("no appearance cards\n\(app.debugDescription)")
            return nil
        }
        let light = app.buttons["settings.appearance.card.light"]
        let deadline = Date().addingTimeInterval(10)
        while !light.isHittable, Date() < deadline { Self.pause(0.3) }
        // The demo's scroll and the cards' own drawing have no signal to wait on.
        Self.pause(1.5)
        return cards
    }

    /// Each look chosen, at the default and the largest text size, on a light and a dark phone.
    /// One test per text size, so a launch that loses XCTest's connection (seen once on a fleet 16e,
    /// 2026-12-04) costs half the captures, not all of them.
    @MainActor func testCaptureDefaultText() {
        capture([("light", .light, "light"), ("dark", .dark, "dark"),
                 ("system", .light, "system-on-light"), ("system", .dark, "system-on-dark")], extra: [])
    }

    @MainActor func testCaptureLargestText() {
        capture([("light", .light, "ax-light"), ("dark", .dark, "ax-dark"),
                 ("system", .light, "ax-system-on-light"), ("system", .dark, "ax-system-on-dark")], extra: Self.largestText)
    }

    @MainActor
    private func capture(_ cases: [(selection: String, look: XCUIDevice.Appearance, name: String)], extra: [String]) {
        for item in cases {
            let app = launch(selection: item.selection, look: item.look, extra: extra)
            guard let cards = cards(app) else { app.terminate(); continue }
            for mode in ["light", "dark", "system"] {
                let card = app.buttons["settings.appearance.card.\(mode)"]
                XCTAssertTrue(card.exists, "\(item.name): no \(mode) card")
                XCTAssertEqual(card.isSelected, mode == item.selection, "\(item.name): \(mode) card's selected trait")
            }
            attach(cards, in: app, name: "cards~workspace~\(item.name)")
            app.terminate()
        }
    }

    /// One clip: Light chosen on a dark phone, then Dark, System and Light again, each tap moving the
    /// selection and the app's look with it.
    @MainActor
    func testSelectingCards() {
        let app = launch(selection: "light", look: .dark)
        guard cards(app) != nil else { app.terminate(); return }
        mark("start")
        Self.pause(0.8)
        for mode in ["dark", "system", "light"] {
            let card = app.buttons["settings.appearance.card.\(mode)"]
            card.tap()
            Self.pause(1.4)
            XCTAssertTrue(card.isSelected, "\(mode) is selected after its tap")
        }
        mark("end")
        app.terminate()
    }

    /// A clip's edge: printed, and kept as a `clip~STYLE~EVENT` attachment, whose timestamp the
    /// exported attachments' manifest carries when the run's console log is not in the evidence.
    @MainActor
    private func mark(_ event: String) {
        let line = "APPEARANCECARDS clip=workspace event=\(event) t=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        let note = XCTAttachment(string: line)
        note.name = "clip~workspace~\(event)"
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
