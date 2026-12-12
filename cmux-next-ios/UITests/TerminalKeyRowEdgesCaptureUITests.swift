import XCTest

/// The terminal key row's captures for a before and after (Aziz, 2026-12-04: the trailing edge of the
/// key row's scroller cut keys off hard against Customize Keys while the leading edge faded them): the
/// row at rest, 12 and 60 pt from rest and at its end, keyboard down and up, dark and light, each a
/// full screenshot named `uistate~~keyrow-edges~~STATE~~LOOK` with the row's frames beside it. It uses
/// only the launch arguments an app from before the fade understands (`-cmux-mobile-keybar-offset`
/// POINTS or `end`), so the UX parity step (`ux-parity=TerminalKeyRowEdgesCaptureUITests base=SHA`) runs
/// the same captures on the base app. TerminalKeyRowEdgesUITests measures them.
final class TerminalKeyRowEdgesCaptureUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .dark
    }

    @MainActor
    func testCapturesDark() throws {
        capture(look: "dark", appearance: .dark)
    }

    @MainActor
    func testCapturesLight() throws {
        capture(look: "light", appearance: .light)
    }

    @MainActor
    private func capture(look: String, appearance: XCUIDevice.Appearance) {
        XCUIDevice.shared.appearance = appearance
        for (name, start) in [("rest", nil), ("from-rest-12", "12"), ("mid-60", "60"), ("end", "end")] as [(String, String?)] {
            let app = keyRowOpen(look: look, start: start, hidden: false)
            keyRowAttach(Capture(app: app, look: look, name: "\(name)-down", hidden: false))
            keyRowRaiseKeyboard(app)
            let up = Capture(app: app, look: look, name: "\(name)-up", hidden: false)
            XCTAssertTrue(up.frames.keyboardUp, "\(look) \(name): no keyboard on screen")
            keyRowAttach(up)
            app.terminate()
        }
    }
}
