import XCTest

/// The Caret Trace developer switch (`debug.caretTrace`, CmuxMobileShell's `CaretTrace`) in the
/// running app: switched on live through `cmux-dev://switch`, Chief's composer focused and typed in,
/// then switched off. Its file, `Documents/caret-trace/caret-trace.txt`, holds the start, the focus,
/// the keyboard's notifications, caret readings only where they changed, and the stop, and nothing
/// after the stop. The launch argument's probe (`-cmux-mobile-kbd-pin-trace`, its `file=`) gives the
/// app's Documents folder on the simulator.
///
/// XCUITest's `open(_:)` can start the app again to hand it the link (seen on iOS 27.2: the file's
/// `ev=start` after the Off link, with the switch still on at launch, then its `ev=stop` once the
/// link applied). So the test reads from the first start to the last stop, and both a start and a
/// stop the switch made live, in one process, are in the file.
final class CaretTraceUITests: XCTestCase {
    @MainActor
    func testTheSwitchWritesTheCaretToItsFileWhileOn() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmux-mobile-kbd-pin-trace"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        let field = app.textViews["conversation.composer.text"]
        let probe = app.staticTexts["debug.kbd-pin"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "the keyboard pin probe")
        app.open(URL(string: "cmux-dev://switch?name=debug.caretTrace&reset=1")!)
        pause(1)

        let documents = try XCTUnwrap(documentsFolder(probe), "the probe's file=")
        let folder = documents.appendingPathComponent("caret-trace", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)

        app.open(URL(string: "cmux-dev://switch?name=debug.caretTrace&value=on")!)
        pause(1)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard came up")
        field.typeText("caret trace")
        pause(1.5)
        app.open(URL(string: "cmux-dev://switch?name=debug.caretTrace&value=off")!)
        pause(1)
        if !app.keyboards.firstMatch.exists { field.tap(); _ = app.keyboards.firstMatch.waitForExistence(timeout: 5) }
        field.typeText(" off")
        pause(1.5)

        let url = folder.appendingPathComponent("caret-trace.txt")
        let trace = try String(contentsOf: url, encoding: .utf8)
        let attachment = XCTAttachment(string: trace)
        attachment.name = "caret-trace.txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        let lines = trace.split(separator: "\n").map(String.init)
        for line in lines.prefix(80) { print("caret-trace \(line)") }

        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("t=") && $0.contains(" wall=") }, "every line has its time and the wall clock")
        let start = try XCTUnwrap(lines.firstIndex { $0.contains(" ev=start ") }, "the start line")
        let stop = try XCTUnwrap(lines.lastIndex { $0.hasSuffix(" ev=stop") }, "the stop line")
        XCTAssertLessThan(start, stop)
        let focus = try XCTUnwrap(lines.firstIndex { $0.hasSuffix(" ev=focus field=conversation.composer.text") }, "the focus line")
        XCTAssertTrue((start..<stop).contains(focus))
        XCTAssertTrue(lines[start..<stop].contains { $0.contains(" ev=willShow ") || $0.contains(" ev=didShow ") },
                      "the keyboard's notifications")

        let readings = lines[start..<stop].filter { $0.contains(" field=conversation.composer.text ") && $0.contains(" crm=") }
        XCTAssertGreaterThan(readings.count, 1, "caret readings while typing")
        for token in ["win=", "kb=", "dg=", "cr=", "crn=", "crm=", "vis=", "gl=", "tvo=", "tvc=", "tvh=", "tvs=", "sel=", "tl=", "ln=", "lp="] {
            XCTAssertTrue(readings.allSatisfy { $0.contains(" \(token)") }, "every reading has \(token)")
        }
        XCTAssertTrue(readings.contains { $0.contains(" sel=11,0 ") || $0.contains(" tl=11 ") }, "a reading after the typing")
        // Written only on a change: two readings in a row never match past their times and the caret's opacity.
        let shapes = readings.map(Self.shape)
        for (earlier, later) in zip(shapes, shapes.dropFirst()) {
            XCTAssertNotEqual(earlier, later, "a reading repeated with nothing moved")
        }
        XCTAssertFalse(lines[(stop + 1)...].contains { $0.contains(" crm=") }, "nothing written after the switch went off")
        XCTAssertFalse(lines.contains { $0.contains(" tl=15 ") }, "the typing after the switch went off is not in the file")
        app.terminate()
    }

    /// A reading without its time, its wall clock and the caret's opacity.
    private static func shape(_ line: String) -> String {
        line.split(separator: " ").compactMap { token -> String? in
            if token.hasPrefix("t=") || token.hasPrefix("wall=") { return nil }
            if token.hasPrefix("cr=") { return token.split(separator: ",").prefix(3).joined(separator: ",") }
            return String(token)
        }.joined(separator: " ")
    }

    /// The app's Documents folder, from the probe's `file=` (its trace file in Documents).
    @MainActor private func documentsFolder(_ probe: XCUIElement) -> URL? {
        let value = probe.value as? String ?? ""
        guard let token = value.split(separator: " ").first(where: { $0.hasPrefix("file=") }) else { return nil }
        let path = token.dropFirst("file=".count).replacingOccurrences(of: "%20", with: " ")
        return URL(fileURLWithPath: path).deletingLastPathComponent()
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
}
