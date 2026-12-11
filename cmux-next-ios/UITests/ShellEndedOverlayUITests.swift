import UIKit
import XCTest

/// I20 (Aziz, 2026-12-03): "I briefly get a Shell ended banner in the middle of opening a workspace
/// focused on a terminal." The `shell-open-*` demos open a terminal-focused workspace while the
/// Mac's trees arrive (DemoDriver+ShellOpen): its terminal parked by the Mac's lazy start, then
/// starting, then running. "The shell ended." must never show while it opens, in any sample, and
/// no card shows at all since Aziz's "I should never see this": a shell that truly ended
/// (`shell-ended`) says "Process exited" by the composer with Restart Shell Here, as the Mac does,
/// and an agent chat whose tab closed (`agent-tab-closed`) goes back with no "Tab closed" card.
final class ShellEndedOverlayUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testWarmSwitchToAParkedTerminalNeverShowsShellEnded() {
        for dark in [false, true] { neverShowsShellEnded(demo: "shell-open-parked", seconds: 8, dark: dark) }
    }

    @MainActor func testColdLaunchFromLastKnownRowsNeverShowsShellEnded() {
        for dark in [false, true] { neverShowsShellEnded(demo: "shell-open-cold", seconds: 10, dark: dark) }
    }

    @MainActor func testSlowAttachNeverShowsShellEnded() {
        for dark in [false, true] { neverShowsShellEnded(demo: "shell-open-slow", seconds: 13, dark: dark) }
    }

    /// Aziz (2026-12-03, TestFlight): "get rid of this shell completed completely, I should never
    /// see this". No card over the terminal ever, a truly ended shell included: the page keeps its
    /// last screen and the top toast says what the Mac's status line says ("Process
    /// exited"), with the Mac's Restart Shell Here, readable in light and dark.
    @MainActor func testATrulyEndedShellSaysProcessExitedWithNoCard() {
        for dark in [false, true] {
            let app = launch("shell-ended", dark: dark)
            let terminal = app.buttons["terminal.key.control"].firstMatch
            XCTAssertTrue(terminal.waitForExistence(timeout: 20), "the terminal page opened")
            attach(app, "ended-\(dark ? "dark" : "light")-1-live")
            let line = app.descendants(matching: .any)["terminal.connectionLine"].firstMatch
            XCTAssertTrue(line.waitForExistence(timeout: 15), "a shell that ended says so in the top toast")
            // Under the page's top bar (Back and the tab strip stay clear), above the key row.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the toast settles")], timeout: 0.8)
            let back = app.buttons["chevron.left"].firstMatch
            if back.exists {
                XCTAssertGreaterThanOrEqual(line.frame.minY, back.frame.maxY - 0.5,
                                            "\(dark ? "dark" : "light"): the toast sits under the top bar, not over it")
            }
            XCTAssertLessThan(line.frame.maxY, terminal.frame.minY, "\(dark ? "dark" : "light"): the toast sits above the key row")
            XCTAssertTrue(app.staticTexts["Process exited"].firstMatch.exists, "in the Mac's words")
            let card = app.staticTexts["The shell ended."].firstMatch
            XCTAssertFalse(card.exists, "\(dark ? "dark" : "light"): no shell-ended card over the terminal")
            let restart = app.buttons["terminal.restartShell"].firstMatch
            XCTAssertTrue(restart.exists, "with Restart Shell Here")
            XCTAssertEqual(restart.label, "Restart Shell Here")
            // Its label reads against what is behind it in both appearances.
            let contrast = labelContrast(restart.screenshot().image)
            XCTAssertGreaterThan(contrast, 0.02, "\(dark ? "dark" : "light"): Restart Shell Here's label is visible "
                                 + "(\(Int(contrast * 100))% of the button differs from its background)")
            attach(app, "ended-\(dark ? "dark" : "light")-2-exited")
            restartsTheShell(app, restart, "\(dark ? "dark" : "light")")
            attach(app, "ended-\(dark ? "dark" : "light")-3-restarted")
            app.terminate()
        }
    }

    /// The same line at the largest text size, and in landscape where the screen turns (an
    /// unfolded foldable; a phone's app stays portrait): "Process exited" and Restart Shell Here
    /// stay on screen (they wrap; they never run off the edge), still with no card, and a tap on
    /// Restart starts the shell again.
    @MainActor func testProcessExitedFitsAtTheLargestTextSizeAndInLandscape() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch("shell-ended", dark: dark,
                             extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
            XCTAssertTrue(app.buttons["terminal.key.control"].firstMatch.waitForExistence(timeout: 20), "the terminal page opened")
            let restart = app.buttons["terminal.restartShell"].firstMatch
            XCTAssertTrue(restart.waitForExistence(timeout: 15), "\(mode) AX5: Restart Shell Here by the composer")
            for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
                let shape = orientation == .portrait ? "portrait" : "landscape"
                XCUIDevice.shared.orientation = orientation
                Thread.sleep(forTimeInterval: 1)
                let window = app.windows.firstMatch.frame
                XCTAssertTrue(app.staticTexts["Process exited"].firstMatch.exists, "\(mode) AX5 \(shape): in the Mac's words")
                XCTAssertTrue(window.contains(restart.frame), "\(mode) AX5 \(shape): Restart Shell Here is on screen "
                              + "(\(restart.frame) in \(window))")
                XCTAssertFalse(app.staticTexts["The shell ended."].firstMatch.exists, "\(mode) AX5 \(shape): no card")
                attach(app, "ended-\(mode)-ax5-\(shape)")
            }
            XCUIDevice.shared.orientation = .portrait
            Thread.sleep(forTimeInterval: 1)
            restartsTheShell(app, restart, "\(mode) AX5")
            attach(app, "ended-\(mode)-ax5-restarted")
            app.terminate()
        }
    }

    /// Aziz (2026-12-03): "I never want to see it or anything that looks similar to it". An agent
    /// chat whose tab closes on the Mac goes back, as the Mac's tab goes: no "Tab closed" card in
    /// its place, in light and dark.
    @MainActor func testAClosedAgentTabGoesBackWithNoCard() {
        for dark in [false, true] {
            let app = launch("agent-tab-closed", dark: dark)
            // The pushed chat's title: "<chat>, Claude in cmux" (AgentChatScreen's principal item).
            let chat = app.navigationBars.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "Claude in cmux")).firstMatch
            XCTAssertTrue(chat.waitForExistence(timeout: 30), "the agent chat opened\n\(app.debugDescription)")
            attach(app, "agent-closed-\(dark ? "dark" : "light")-1-open")
            // The tab closes 3 s in; the chat waits out a reconnect's 10 s grace, then goes.
            let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: chat)
            wait(for: [gone], timeout: 25)
            Thread.sleep(forTimeInterval: 1)
            attach(app, "agent-closed-\(dark ? "dark" : "light")-2-after-close")
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                XCTAssertFalse(app.staticTexts["Tab closed"].firstMatch.exists, "no \"Tab closed\" card")
                XCTAssertFalse(app.descendants(matching: .any)["agentChat.destination.closed"].firstMatch.exists,
                               "the closed chat's page left the stack")
            }
            app.terminate()
        }
    }

    /// A finger's tap in the middle of Restart Shell Here (the screen's own hit testing decides
    /// what it lands on, not the accessibility tree's guess) starts the shell again: the demo's Mac
    /// lists it running, and the line goes with no card in its place.
    @MainActor private func restartsTheShell(_ app: XCUIApplication, _ restart: XCUIElement, _ label: String) {
        print("ShellEndedOverlayUITests \(label): Restart Shell Here at \(restart.frame), isHittable=\(restart.isHittable)")
        restart.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let line = app.staticTexts["Process exited"].firstMatch
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: line)
        wait(for: [gone], timeout: 10)
        XCTAssertFalse(app.buttons["terminal.restartShell"].firstMatch.exists, "\(label): Restart went with the line")
        XCTAssertFalse(app.staticTexts["The shell ended."].firstMatch.exists, "\(label): no card after the restart")
        XCTAssertTrue(app.buttons["terminal.key.control"].firstMatch.exists, "\(label): the terminal page stays")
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
        return Double(lumas.filter { abs($0 - median) > 60 }.count) / Double(lumas.count)
    }

    @MainActor private func launch(_ demo: String, dark: Bool = false, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", demo] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    /// Samples the screen for `seconds` from launch, as fast as the accessibility tree answers:
    /// "The shell ended." in no sample, and the terminal page on screen at the end.
    @MainActor private func neverShowsShellEnded(demo: String, seconds: TimeInterval, dark: Bool) {
        let mode = dark ? "dark" : "light"
        let app = launch(demo, dark: dark)
        defer { app.terminate() }
        let ended = app.staticTexts["The shell ended."].firstMatch
        let terminal = app.buttons["terminal.key.control"].firstMatch
        let deadline = Date().addingTimeInterval(seconds)
        var samples = 0
        var opened = false
        while Date() < deadline {
            samples += 1
            if ended.exists {
                attach(app, "FAIL-\(demo)-\(mode)-shell-ended")
                XCTFail("\(demo) \(mode): \"The shell ended.\" showed while the workspace opened (sample \(samples))")
                return
            }
            if !opened, terminal.exists {
                opened = true
                attach(app, "\(demo)-\(mode)-1-opening")
            }
        }
        XCTAssertTrue(opened, "\(demo) \(mode): the terminal page opened")
        XCTAssertFalse(app.buttons["terminal.restartShell"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Process exited"].firstMatch.exists)
        attach(app, "\(demo)-\(mode)-2-live")
        print("ShellEndedOverlayUITests \(demo) \(mode): \(samples) samples, no overlay")
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
