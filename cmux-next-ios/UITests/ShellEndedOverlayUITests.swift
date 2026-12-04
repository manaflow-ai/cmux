import UIKit
import XCTest

/// I20 (Aziz, 2026-12-03): "I briefly get a Shell ended banner in the middle of opening a workspace
/// focused on a terminal." The `shell-open-*` demos open a terminal-focused workspace while the
/// Mac's trees arrive (DemoDriver+ShellOpen): its terminal parked by the Mac's lazy start, then
/// starting, then running. "The shell ended." must never show while it opens, in any sample. A
/// shell that truly ended (`shell-ended`) still shows it with Restart Shell Here.
final class ShellEndedOverlayUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testWarmSwitchToAParkedTerminalNeverShowsShellEnded() {
        neverShowsShellEnded(demo: "shell-open-parked", seconds: 8)
    }

    @MainActor func testColdLaunchFromLastKnownRowsNeverShowsShellEnded() {
        neverShowsShellEnded(demo: "shell-open-cold", seconds: 10)
    }

    @MainActor func testSlowAttachNeverShowsShellEnded() {
        neverShowsShellEnded(demo: "shell-open-slow", seconds: 13)
    }

    @MainActor func testATrulyEndedShellShowsTheOverlay() {
        for dark in [false, true] {
            let app = launch("shell-ended", dark: dark)
            let ended = app.staticTexts["The shell ended."].firstMatch
            let terminal = app.buttons["terminal.key.control"].firstMatch
            XCTAssertTrue(terminal.waitForExistence(timeout: 20), "the terminal page opened")
            attach(app, "ended-\(dark ? "dark" : "light")-1-live")
            XCTAssertTrue(ended.waitForExistence(timeout: 15), "a shell that ended shows the overlay")
            let restart = app.buttons["Restart Shell Here"].firstMatch
            XCTAssertTrue(restart.exists, "with Restart Shell Here")
            // Its label reads against its fill in both appearances (dark once drew white on white).
            let contrast = labelContrast(restart.screenshot().image)
            XCTAssertGreaterThan(contrast, 0.02, "\(dark ? "dark" : "light"): Restart Shell Here's label is visible "
                                 + "(\(Int(contrast * 100))% of the button's middle differs from its fill)")
            attach(app, "ended-\(dark ? "dark" : "light")-2-overlay")
            app.terminate()
        }
    }

    /// The share of the button's middle band (where its label sits) whose luminance is far
    /// from the band's median: a label the fill hides leaves next to none.
    private func labelContrast(_ image: UIImage) -> Double {
        guard let cg = image.cgImage else { return 0 }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        var lumas: [Double] = []
        for y in (height / 4)..<(height * 3 / 4) {
            for x in (width / 5)..<(width * 4 / 5) {
                let i = (y * width + x) * 4
                lumas.append(0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2]))
            }
        }
        guard !lumas.isEmpty else { return 0 }
        let median = lumas.sorted()[lumas.count / 2]
        return Double(lumas.filter { abs($0 - median) > 100 }.count) / Double(lumas.count)
    }

    @MainActor private func launch(_ demo: String, dark: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", demo]
        app.launch()
        return app
    }

    /// Samples the screen for `seconds` from launch, as fast as the accessibility tree answers:
    /// "The shell ended." in no sample, and the terminal page on screen at the end.
    @MainActor private func neverShowsShellEnded(demo: String, seconds: TimeInterval) {
        let app = launch(demo)
        defer { app.terminate() }
        let ended = app.staticTexts["The shell ended."].firstMatch
        let terminal = app.buttons["terminal.key.control"].firstMatch
        let deadline = Date().addingTimeInterval(seconds)
        var samples = 0
        var opened = false
        while Date() < deadline {
            samples += 1
            if ended.exists {
                attach(app, "FAIL-\(demo)-shell-ended")
                XCTFail("\(demo): \"The shell ended.\" showed while the workspace opened (sample \(samples))")
                return
            }
            if !opened, terminal.exists {
                opened = true
                attach(app, "\(demo)-1-opening")
            }
        }
        XCTAssertTrue(opened, "\(demo): the terminal page opened")
        XCTAssertFalse(app.buttons["Restart Shell Here"].firstMatch.exists)
        attach(app, "\(demo)-2-live")
        print("ShellEndedOverlayUITests \(demo): \(samples) samples, no overlay")
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
