import XCTest

/// The onboarding intro's previews are of the device they are read on (Aziz, 2026-12-22: "a normal
/// iPhone preview should not be shown in iPhone Duo onboarding"): each has the exact shape of the
/// display the app is on, and takes the new one when the device turns, without leaving its page.
/// Run it on an iPhone, an iPad (`device=ipad-13`) and iPhone Duo folded and unfolded.
final class OnboardingDevicePreviewUITests: UIStateCaptureCase {
    @MainActor func testPreviewsHaveTheDisplaysShapeLight() { walk(.light) }
    @MainActor func testPreviewsHaveTheDisplaysShapeDark() { walk(.dark) }

    @MainActor
    private func walk(_ look: Look) {
        let device = XCUIDevice.shared
        device.appearance = look.device
        device.orientation = .portrait
        defer { device.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO",
                                "-cmuxMobile.settings.appearance", look.rawValue]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["setup.intro.dot.terminal"].waitForExistence(timeout: 20), "intro\n\(app.debugDescription)")
        for page in ["terminal", "agent", "chief", "browser"] {
            app.buttons["setup.intro.dot.\(page)"].tap()
            check(app, page: page, turn: "upright", look: look)
        }
        // The strip is up and on a page: turning redraws that page's preview in place.
        app.buttons["setup.intro.dot.agent"].tap()
        for (turn, orientation) in [("sideways", UIDeviceOrientation.landscapeLeft), ("upright-again", .portrait)] {
            device.orientation = orientation
            check(app, page: "agent", turn: turn, look: look)
            XCTAssertTrue(app.buttons["setup.intro.dot.agent"].isSelected, "turning keeps the page")
        }
    }

    /// `page`'s preview is in the middle, whole, in the shape of the app's display.
    @MainActor
    private func check(_ app: XCUIApplication, page: String, turn: String, look: Look) {
        let shot = app.descendants(matching: .any)["setup.intro.page.\(page)"].firstMatch
        let window = app.windows.firstMatch
        var last = ""
        let deadline = Date().addingTimeInterval(8)
        var good = false
        while !good, Date() < deadline {
            let frame = shot.exists ? shot.frame : .zero, screen = window.frame
            let ratio = frame.width / max(frame.height, 1), expected = screen.width / max(screen.height, 1)
            good = abs(ratio / expected - 1) < 0.01 && abs(frame.midX - screen.midX) < 8 && screen.contains(frame)
            last = "preview \(frame) (\(ratio)) on a display \(screen) (\(expected))"
            if !good { Self.pause(0.25) }
        }
        XCTAssertTrue(good, "\(page), \(turn), \(look.rawValue): \(last)")
        Self.pause(0.6)
        let size = window.frame.size
        let picture = XCTAttachment(screenshot: Self.display(of: app))
        picture.lifetime = .keepAlways
        picture.name = "uistate~~preview~~\(page)-\(turn)-\(Int(size.width))x\(Int(size.height))~~\(look.rawValue)"
        add(picture)
    }
}
