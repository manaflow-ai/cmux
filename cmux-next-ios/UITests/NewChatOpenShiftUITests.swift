import XCTest

/// Aziz, 2026-12-15, on his iPhone: "Opening a new agent chat results in a slight shift in the text."
/// A workspace whose agent tab no one sent a message in opens on the new-chat prompt ("What should
/// Claude do?"). The prompt must be drawn where it rests from its first frame: the push slides the
/// page in sideways, and nothing moves the prompt up or down on the way or when the push lands.
///
/// The app's per-frame transcript trace (`-cmux-mobile-kbd-trace`, `ChatTranscriptController.traceLine`)
/// gives the prompt's middle as drawn (`emptyMid`, window points, presentation layers) for every frame
/// of the open; XCUITest's own reads wait for the app to go idle and never see a move that comes back.
/// Every frame the prompt shows must be within 1 pt of where it rests. Light and dark, a cold and a
/// warm open; each open's frames and screenshots are attached.
final class NewChatOpenShiftUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testNewChatPromptStaysPutWhileItOpensDark() { check("dark") }
    @MainActor func testNewChatPromptStaysPutWhileItOpensLight() { check("light") }

    @MainActor
    private func check(_ look: String) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", look, "-cmux-mobile-demo", "new-chat-workspaces",
                                "-cmux-mobile-kbd-trace", "-cmux-mobile-kbd-pin-trace"]
        app.launch()
        app.passFirstRunSetup()
        defer { app.terminate() }
        XCTAssertTrue(app.collectionViews["workspaces.list"].firstMatch.waitForExistence(timeout: 30),
                      "the Workspaces list\n\(app.debugDescription)")
        let probe = app.descendants(matching: .any)["debug.kbd-pin"].firstMatch
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "the trace's probe")
        guard let pinTrace = (probe.value as? String ?? "").split(separator: " ").first(where: { $0.hasPrefix("file=") })
            .map({ String($0.dropFirst(5)).replacingOccurrences(of: "%20", with: " ") }) else {
            return XCTFail("the probe names no trace file")
        }
        let trace = URL(fileURLWithPath: pinTrace).deletingLastPathComponent().appendingPathComponent("kbd-trace.txt").path
        settle(1.5)
        for (row, name) in [("ws-cmux", "cold"), ("ws-web", "warm"), ("ws-cmux", "again")] {
            open(app, row: row, trace: trace, "\(look) \(name) \(row)")
        }
    }

    /// One frame of the trace: its time, the transcript it belongs to, the prompt's middle and the
    /// page's left edge, as drawn, and the whole line.
    struct Frame {
        var t: Double, ctl: String, mid: Double, pageX: Double, line: String
    }

    @MainActor
    private func open(_ app: XCUIApplication, row id: String, trace: String, _ name: String) {
        let row = app.buttons["MobileWorkspaceRow-\(id)"].firstMatch
        let list = app.collectionViews["workspaces.list"].firstMatch
        var tries = 0
        while !(row.exists && row.isHittable), tries < 6 {
            list.swipeUp(velocity: .slow)
            tries += 1
        }
        guard row.exists, row.isHittable else { return XCTFail("\(name): no row \(id)\n\(app.debugDescription)") }
        let mark = (try? FileManager.default.attributesOfItem(atPath: trace)[.size] as? Int) ?? 0
        row.tap()
        let prompt = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'What should'")).firstMatch
        let shown = prompt.waitForExistence(timeout: 10)
            || app.descendants(matching: .any)["agentChat.emptyState"].firstMatch.waitForExistence(timeout: 2)
        XCTAssertTrue(shown, "\(name): the new-chat prompt shows\n\(app.debugDescription)")
        settle(2.5)
        attach(app, "new-chat-open-\(name.replacingOccurrences(of: " ", with: "-"))")
        let frames = Self.frames(trace, from: mark)
        // The page that opened: the transcript whose page rests at the window's left edge at the end.
        let byPage = Dictionary(grouping: frames, by: \.ctl)
        let opened = byPage.values.filter { abs($0.last?.pageX ?? 99) < 1 }.max { $0.count < $1.count } ?? []
        let note = XCTAttachment(string: opened.map(\.line).joined(separator: "\n"))
        note.name = "new-chat-open-\(name.replacingOccurrences(of: " ", with: "-"))-frames.txt"
        note.lifetime = .keepAlways
        add(note)
        guard let rest = opened.last else { return XCTFail("\(name): the trace drew no frame of the prompt") }
        XCTAssertGreaterThan(opened.count, 5, "\(name): too few frames of the prompt in the trace")
        let worst = opened.max { abs($0.mid - rest.mid) < abs($1.mid - rest.mid) }!
        print("NEW_CHAT_OPEN_SHIFT \(name) frames=\(opened.count) rest=\(rest.mid) worst=\(worst.mid) at t=\(worst.t)")
        XCTAssertLessThanOrEqual(abs(worst.mid - rest.mid), 1,
                                 "\(name): the prompt was drawn \(String(format: "%.1f", worst.mid - rest.mid)) pt off its rest "
                                 + "(\(rest.mid)) at t=\(worst.t): \(worst.line)")
        let back = app.buttons["Back"].firstMatch
        if back.exists, back.isHittable {
            back.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45)),
                       withVelocity: .fast, thenHoldForDuration: 0)
        }
        XCTAssertTrue(list.waitForExistence(timeout: 5), "\(name): back on the Workspaces list")
        settle(1.5)
    }

    /// The workspace-tab transcript frames written after `offset`, where the prompt shows.
    static func frames(_ path: String, from offset: Int) -> [Frame] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(offset))
        let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").compactMap { raw in
            let line = String(raw)
            guard line.contains("mode=tab") else { return nil }
            var fields: [String: String] = [:]
            for part in line.split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
            }
            guard let mid = fields["emptyMid"].flatMap(Double.init), let alpha = fields["emptyAlpha"].flatMap(Double.init), alpha > 0,
                  let t = fields["t"].flatMap(Double.init), let ctl = fields["ctl"] else { return nil }
            return Frame(t: t, ctl: ctl, mid: mid, pageX: fields["pageX"].flatMap(Double.init) ?? 99, line: line)
        }
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
