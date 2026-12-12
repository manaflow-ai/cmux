import XCTest

/// User report 2026-11-05: toggling the keyboard in quick succession (a second
/// press while the keyboard is still moving) moved the terminal's composer
/// without animation. Every interrupted toggle must carry the composer from
/// where it is on screen, riding the keyboard, never in one frame.
///
/// The `ws-terminal-kbd-toggles` demo presses the key row's keyboard key (the
/// same `toggleKeyboard()` a tap calls) again 0.03 to 0.45 s into the
/// keyboard's hide, dismisses its show as early, then presses three times in
/// a row; each pair starts from the keyboard state it names. The app's
/// keyboard-pin probe (`-cmux-mobile-kbd-pin-trace`) reads the composer field
/// as drawn on every display frame and counts the frames where it jumped
/// (`fj`) or was drawn below its resting place (`fbl`), with the keyboard
/// notifications UIKit posted (`evlog`).
final class KeyboardToggleInterruptUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A failed assertion stops the test before any `defer`: the next suite starts light.
    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        super.tearDown()
    }

    @MainActor
    func testInterruptedKeyboardTogglesAnimateTheComposer() throws {
        try toggles(in: .light)
    }

    /// The composer's glass and the keyboard draw differently in dark: the same toggles.
    @MainActor
    func testInterruptedKeyboardTogglesAnimateTheComposerInDark() throws {
        try toggles(in: .dark)
    }

    @MainActor
    private func toggles(in appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-kbd-toggles", "-cmux-mobile-kbd-pin-trace"]
        app.launch()

        let field = app.textViews["terminal.composer.field"]
        let probe = app.staticTexts["debug.kbd-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "terminal composer\n\(app.debugDescription)")
        XCTAssertTrue(probe.waitForExistence(timeout: 5), "the app's keyboard pin probe (-cmux-mobile-kbd-pin-trace)")
        attach(app, "rest")

        // The demo's toggles take about 40 s (a slow simulator host stalled one past 90 s); read
        // the probe only between them.
        let deadline = Date().addingTimeInterval(240)
        var line = probe.value as? String ?? ""
        while Date() < deadline, !line.contains("demo=done") {
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            line = probe.value as? String ?? ""
        }
        print("kbd-toggles probe: \(line)")
        XCTContext.runActivity(named: "probe: \(line)") { _ in }
        attach(app, "end")
        XCTAssertTrue(line.contains("demo=done"), "the toggle demo finished (\(line))")
        let values = Dictionary(line.split(separator: " ").compactMap { pair -> (String, String)? in
            let kv = pair.split(separator: "=", maxSplits: 1)
            return kv.count == 2 ? (String(kv[0]), String(kv[1])) : nil
        }, uniquingKeysWith: { _, last in last })
        // The app's per-frame trace (keyboard and field as drawn, keyboard
        // notifications, demo steps), for the report's frame plots.
        if let path = values["file"]?.replacingOccurrences(of: "%20", with: " "),
           let trace = try? String(contentsOfFile: path, encoding: .utf8) {
            print("kbd-toggles trace begin")
            for row in trace.split(separator: "\n") where row.contains("demo=") || row.contains("ev=") || row.contains(" fb=") {
                print("kbd-trace \(row)")
            }
            print("kbd-toggles trace end")
            let attachment = XCTAttachment(string: trace)
            attachment.name = "kbd-pin-trace.txt"
            attachment.lifetime = .keepAlways
            add(attachment)
        } else {
            print("kbd-toggles trace unreadable at \(values["file"] ?? "-")")
        }
        // The demo dismisses a show 0.03 to 0.45 s after the keyboard's will-change. On iOS 27.2
        // the early ones are reversed by a hide posted outside any animation, which drew the
        // composer below its resting place, off the screen, for a few frames, whether or not a
        // frame caught it mid-step.
        let below = values["fbl"].flatMap { Int($0) }
        XCTAssertNotNil(below, "the probe counts frames below rest (\(line))")
        let rest = values["fbrest"].flatMap { Double($0) } ?? -1
        XCTAssertGreaterThan(rest, 0, "the probe found where the composer rests with no keyboard (\(line))")
        XCTAssertEqual(below, 0, "the composer was drawn below its resting place (bottom \(values["fbrest"] ?? "?")) on \(below ?? -1) frames, lowest \(values["fbmax"] ?? "?"); keyboard events \(values["evlog"] ?? "?")")
        let jumps = values["fj"].flatMap { Int($0) }
        XCTAssertNotNil(jumps, "the probe counts jumps (\(line))")
        XCTAssertEqual(jumps, 0, "the composer jumped instead of riding the keyboard: largest \(values["fjmax"] ?? "?") pt at \(values["fjlog"] ?? "?"); keyboard events \(values["evlog"] ?? "?")")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
