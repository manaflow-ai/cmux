import XCTest

/// The composers' height and their attachment strip, as before #55892 (the iOS owner asked to
/// undo it, 2026-11-28): the terminal composer grows to classic cmux iOS's 14 lines and the agent
/// chat's to six, then the draft scrolls inside; an attachment strip stacks over the field and
/// adds its own height to the composer, and the page above moves up with it.
///
/// The app drives its own composer under the DEBUG `-cmux-mobile-composer-proof`
/// (`ComposerProof`) and reports on `composer.proof.<screen>`:
/// - the card's height at 1, 5 and 20 lines with 0, 2 and 5 attachments, keyboard down and up,
///   and its share of the space above the keyboard;
/// - the frames the page's rows moved after adding or removing 1, 2 and 5 attachments.
/// Each test attaches its readings (`composer-proof-*`) and a screenshot.
@MainActor
final class ComposerHeightCapUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// The terminal grows past six lines (to 14), and the strip moves its rows and makes the
    /// composer taller.
    func testTerminalGrowsToFourteenLinesAndTheStripAddsItsHeight() throws {
        let readings = try proof(screen: "terminal", demo: "ws-terminal-idle")
        XCTAssertFalse(readings.shifts.filter { $0.frames > 0 }.isEmpty, "terminal: adding an attachment moves the rows")
        let tallest = try XCTUnwrap(readings.height(lines: 20, attachments: 0, keyboard: true))
        let five = try XCTUnwrap(readings.height(lines: 5, attachments: 0, keyboard: true))
        XCTAssertGreaterThan(tallest, five + 3 * 22, "terminal: 20 lines grow the composer well past six")
        assertStripAddsItsHeight(readings, screen: "terminal")
    }

    /// The chat stops at six lines, and the strip moves the transcript and makes the composer
    /// taller.
    func testChatStopsAtSixLinesAndTheStripAddsItsHeight() throws {
        let readings = try proof(screen: "chat", demo: "kbd-chat")
        XCTAssertFalse(readings.shifts.filter { $0.frames > 0 }.isEmpty, "chat: adding an attachment moves the transcript")
        for keyboard in [false, true] {
            let five = try XCTUnwrap(readings.height(lines: 5, attachments: 0, keyboard: keyboard))
            let capped = try XCTUnwrap(readings.height(lines: 20, attachments: 0, keyboard: keyboard))
            // The card's one-line layout is a shorter row (the controls sit beside the field), so the
            // cap is read from five lines: the sixth, 22 pt, is the last the card grows.
            XCTAssertLessThanOrEqual(capped - five, 22 + 4, "chat: 20 lines stop at the six-line cap")
        }
        assertStripAddsItsHeight(readings, screen: "chat")
    }

    /// The cap's variants: 4, 6 and 8 lines, the tallest draft with the keyboard up, without
    /// and with two attachments (screenshots `cap-<n>-lines-*`).
    func testCapGallery() throws {
        var rows: [String] = []
        defer { attachText("composer-cap-gallery", rows.joined(separator: "\n")) }
        for screen in [("terminal", "ws-terminal-idle"), ("chat", "kbd-chat")] {
            for cap in [4, 6, 8] {
                let readings = try proof(screen: screen.0, demo: screen.1, name: "cap-\(cap)-lines-\(screen.0)",
                                         extra: ["-cmux-mobile-composer-proof-gallery", "-cmux-mobile-composer-max-lines", "\(cap)"])
                rows += readings.lines.map { "\(screen.0) cap=\(cap) \($0)" }
            }
        }
    }

    /// The strip stacks over the field and adds its height: two attachments over five lines are
    /// taller than five lines alone by about the strip, keyboard down and up, and five over 20
    /// lines (the field at its cap, keyboard down) taller than the cap alone.
    private func assertStripAddsItsHeight(_ readings: Readings, screen: String) {
        for keyboard in [false, true] {
            guard let plain = readings.height(lines: 5, attachments: 0, keyboard: keyboard),
                  let two = readings.height(lines: 5, attachments: 2, keyboard: keyboard) else {
                XCTFail("\(screen): no heights read at five lines")
                return
            }
            XCTAssertGreaterThan(two, plain + 68 / 2, "\(screen): two attachments add the strip's height (keyboard \(keyboard ? "up" : "down"))")
        }
        guard let capped = readings.height(lines: 20, attachments: 0, keyboard: false),
              let full = readings.height(lines: 20, attachments: 5, keyboard: false) else {
            XCTFail("\(screen): no heights read at 20 lines")
            return
        }
        XCTAssertGreaterThan(full, capped + 68 / 2, "\(screen): at the cap, attachments still add the strip's height")
    }

    // MARK: Readings

    struct Shift { var lines: Int; var adding: Bool; var attachments: Int; var frames: Int; var max: Double }
    struct Height { var lines: Int; var attachments: Int; var keyboard: Bool; var card: Double; var frac: Double; var caret: String }
    struct Readings {
        var lines: [String]
        var heights: [Height]
        var shifts: [Shift]
        func height(lines: Int, attachments: Int, keyboard: Bool) -> Double? {
            heights.first { $0.lines == lines && $0.attachments == attachments && $0.keyboard == keyboard }?.card
        }
    }

    private func proof(screen: String, demo: String, name: String? = nil, extra: [String] = []) throws -> Readings {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", demo, "-cmux-mobile-composer-proof"] + extra
        app.launch()
        defer { app.terminate() }
        let label = name ?? screen
        let probe = app.descendants(matching: .any)["composer.proof.\(screen)"]
        XCTAssertTrue(probe.waitForExistence(timeout: 60), "\(label): the proof started\n\(app.debugDescription)")
        let done = NSPredicate(format: "value BEGINSWITH 'done'")
        let finished = XCTWaiter().wait(for: [expectation(for: done, evaluatedWith: probe)], timeout: 180) == .completed
        let value = (probe.value as? String) ?? ""
        attachText("composer-proof-\(label)", value)
        attachScreenshot(app, label)
        XCTAssertTrue(finished, "\(label): the proof finished: \(value)")
        return parse(value)
    }

    private func parse(_ value: String) -> Readings {
        var heights: [Height] = []
        var shifts: [Shift] = []
        let lines = value.split(separator: "\n").map(String.init).filter { $0 != "done" && $0 != "running" }
        for line in lines {
            var fields: [String: String] = [:]
            for part in line.split(separator: " ") where part.contains("=") {
                let pair = part.split(separator: "=", maxSplits: 1)
                fields[String(pair[0])] = String(pair[1])
            }
            if line.hasPrefix("h ") {
                heights.append(Height(lines: Int(fields["L"] ?? "") ?? 0, attachments: Int(fields["A"] ?? "") ?? 0,
                                      keyboard: fields["kb"] == "up", card: Double(fields["card"] ?? "") ?? 0,
                                      frac: Double(fields["frac"] ?? "") ?? 0, caret: fields["caret"] ?? "-"))
            } else if line.hasPrefix("shift ") {
                shifts.append(Shift(lines: Int(fields["L"] ?? "") ?? 0, adding: line.contains(" add "),
                                    attachments: Int(fields["A"] ?? "") ?? 0, frames: Int(fields["frames"] ?? "") ?? -1,
                                    max: Double(fields["max"] ?? "") ?? 0))
            }
        }
        return Readings(lines: lines, heights: heights, shifts: shifts)
    }

    private func attachText(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attachScreenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
