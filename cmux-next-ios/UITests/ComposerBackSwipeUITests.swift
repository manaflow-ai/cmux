import XCTest

/// Aziz, 2026-12-17: "weird composer bar behavior when I slowly navigate back". With the keyboard up
/// on a pushed screen, a slow back swipe from the left edge slides the screen and the keyboard to
/// the right. The composer must slide with its screen the whole way, rigidly: the same x offset as
/// the screen, the same y, drawn once, and never under the keyboard, both when the swipe is let go
/// early (the pop cancels and the screen comes back) and when it goes through.
///
/// Every composer that docks on the keyboard on a pushed screen: a workspace's agent chat tab, the
/// agent chat pushed from Chief, a workspace's terminal and a pushed Chief conversation, in light
/// and dark. The frames come from the app's own trace (`-cmux-mobile-kbd-pin-trace`, its `cpx`,
/// `cfn`, `cf` and `kb` per display frame, `KeyboardPinTrace.composerPageReading`), read back
/// from its file after each swipe.
///
///     scripts/ios-live/ios-live test test ui=ComposerBackSwipeUITests video
final class ComposerBackSwipeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testWorkspaceAgentChat() { both(.workspaceAgent) }
    @MainActor func testPushedAgentChat() { both(.pushedAgent) }
    @MainActor func testTerminal() { both(.terminal) }
    @MainActor func testChief() { both(.chief) }

    enum Kind: String {
        case workspaceAgent = "workspace-agent-chat", pushedAgent = "pushed-agent-chat", terminal, chief

        var demo: String {
            switch self {
            case .workspaceAgent: "ws-agent-idle"
            case .pushedAgent: "kbd-chat"
            case .terminal: "ws-terminal-idle"
            case .chief: "chief-pushed"
            }
        }

        var field: String {
            switch self {
            case .workspaceAgent, .pushedAgent: "chat.composer.field"
            case .terminal: "terminal.composer.field"
            case .chief: "conversation.composer.text"
            }
        }
    }

    /// How far the composer may sit off its rest place relative to its screen, in points (one
    /// pixel's rounding at 3x, and a little more).
    static let tolerance: CGFloat = 1.5

    @MainActor
    private func both(_ kind: Kind) {
        for look in ["light", "dark"] { run(kind, look: look) }
    }

    @MainActor
    private func run(_ kind: Kind, look: String) {
        let name = "\(kind.rawValue)-\(look)"
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", kind.demo,
                                "-cmuxMobile.settings.appearance", look, "-cmux-mobile-kbd-pin-trace",
                                "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore"]
        app.launch()
        defer { app.terminate() }
        let probe = app.staticTexts["debug.kbd-pin"]
        guard raiseKeyboard(app, kind, name: name), probe.waitForExistence(timeout: 5),
              let file = Self.traceFile(probe) else {
            XCTFail("\(name): keyboard up and the trace's file\n\(app.debugDescription)")
            return
        }
        shot(app, "\(name)-before")

        // 1. Let go under a third of the way, slowly and held: the pop cancels (at 0.45 of the width
        // iOS 26.5 sometimes finished it).
        var from = Self.lines(file).count
        edgeSwipe(app, to: 0.3, velocity: 160, hold: 0.4)
        pause(1.5)
        judge(Self.lines(file).dropFirst(from), name: "\(name) cancelled swipe")
        shot(app, "\(name)-after-cancel")
        XCTAssertTrue(keyboardUp(app), "\(name): a cancelled swipe leaves the keyboard up")

        // 2. Slowly most of the way, held, let go: the pop goes through.
        if !keyboardUp(app) { _ = raiseKeyboard(app, kind, name: name) }
        from = Self.lines(file).count
        edgeSwipe(app, to: 0.8, velocity: 220, hold: 0.3)
        pause(1.5)
        judge(Self.lines(file).dropFirst(from), name: "\(name) finished swipe")
        shot(app, "\(name)-after-commit")
    }

    // MARK: The rule

    /// One display frame of the trace, as far as this test reads it.
    struct Frame {
        let time: String
        /// The composer's screen's x, its width, whether a transition runs.
        let pageX: CGFloat
        let pageWidth: CGFloat
        let transition: Int
        /// The screen's composer fields drawn, and the first one.
        let count: Int
        let field: CGRect?
        /// The keyboard's top as drawn (nil: none).
        let keyboardTop: CGFloat?

        init?(_ line: Substring) {
            var pairs: [Substring: Substring] = [:]
            for token in line.split(separator: " ") {
                guard let eq = token.firstIndex(of: "=") else { continue }
                pairs[token[..<eq]] = token[token.index(after: eq)...]
            }
            guard pairs["ev"] == nil, let x = pairs["cpx"].flatMap({ Double($0) }),
                  let width = pairs["cpw"].flatMap({ Double($0) }), let pop = pairs["cpop"].flatMap({ Int($0) }),
                  let count = pairs["cfn"].flatMap({ Int($0) }) else { return nil }
            time = String(pairs["t"] ?? "?")
            pageX = x
            pageWidth = width
            transition = pop
            self.count = count
            let parts = (pairs["cf"] ?? "-").split(separator: ",").compactMap { Double($0) }
            field = parts.count == 4 ? CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3]) : nil
            keyboardTop = pairs["kb"].flatMap { Double($0) }.map { CGFloat($0) }
        }

        var moving: Bool { transition != 0 || abs(pageX) > 0.5 }
        var text: String {
            "t=\(time) page=\(String(format: "%.1f", pageX)) pop=\(transition) fields=\(count) field="
                + (field.map { String(format: "%.1f,%.1f", $0.minX, $0.minY) } ?? "-")
                + " kb=" + (keyboardTop.map { String(format: "%.1f", $0) } ?? "-")
        }
    }

    /// The composer at rest before the swipe, then each frame that slides its screen: one composer,
    /// at its rest place moved by the screen's x, above the keyboard while the screen is on screen.
    @MainActor
    private func judge(_ lines: ArraySlice<Substring>, name: String) {
        let frames = lines.compactMap(Frame.init)
        guard let start = frames.firstIndex(where: \.moving), start > 0,
              let rest = frames[..<start].last(where: { $0.field != nil }), let restField = rest.field else {
            XCTFail("\(name): no back swipe or no composer at rest in the trace (\(frames.count) frames)")
            return
        }
        // While the screen is still in the window (a finished pop takes it out).
        let sliding = frames[start...].filter { $0.moving && $0.pageX < $0.pageWidth - 1 }
        var bad: [String] = []
        var largest: CGFloat = 0
        for frame in sliding {
            // Where the composer belongs on this frame: its rest place moved by the screen's x. A
            // finished swipe takes it past the window's right edge, where nothing is drawn.
            let expectedX = restField.minX - rest.pageX + frame.pageX
            if expectedX >= frame.pageWidth - 1 { continue }
            guard frame.count == 1, let field = frame.field else {
                bad.append("\(frame.text): \(frame.count) composers drawn")
                continue
            }
            let dx = (field.minX - frame.pageX) - (restField.minX - rest.pageX)
            let dy = field.minY - restField.minY
            largest = max(largest, abs(dx), abs(dy))
            if abs(dx) > Self.tolerance || abs(dy) > Self.tolerance {
                bad.append("\(frame.text): off its screen by dx=\(String(format: "%.1f", dx)) dy=\(String(format: "%.1f", dy))")
            } else if let top = frame.keyboardTop, field.maxY > top + Self.tolerance, field.minX < frame.pageX + frame.pageWidth {
                bad.append("\(frame.text): under the keyboard")
            }
        }
        let report = (["\(name): rest \(rest.text), \(sliding.count) sliding frames, largest drift \(String(format: "%.1f", largest))"]
                      + bad).joined(separator: "\n")
        print("CMUX_COMPOSER_BACK_SWIPE " + report.replacingOccurrences(of: "\n", with: " | "))
        let note = XCTAttachment(string: report + "\n\n" + lines.joined(separator: "\n"))
        note.name = "\(name.replacingOccurrences(of: " ", with: "-"))-trace.txt"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertGreaterThan(sliding.count, 5, "\(name): the trace saw the screen slide")
        XCTAssertTrue(bad.isEmpty, "\(name): the composer left its screen in \(bad.count) of \(sliding.count) frames\n"
                      + bad.prefix(8).joined(separator: "\n"))
    }

    // MARK: Setup

    @MainActor
    private func raiseKeyboard(_ app: XCUIApplication, _ kind: Kind, name: String) -> Bool {
        let field = app.textViews[kind.field]
        if kind == .workspaceAgent || kind == .pushedAgent {
            let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"]
            if collapsed.waitForExistence(timeout: 20), collapsed.isHittable { collapsed.tap() }
        }
        guard field.waitForExistence(timeout: 40) else { return false }
        pause(1.5)
        if !keyboardUp(app) { field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        var up = waitForKeyboard(app)
        let showKeyboard = app.buttons["terminal.key.keyboard"]
        if !up, kind == .terminal, showKeyboard.exists {
            showKeyboard.tap()
            up = waitForKeyboard(app)
        }
        dismissKeyboardTip(app)
        pause(1.0)
        return up && keyboardUp(app)
    }

    // MARK: Gestures

    /// A slow swipe from 1 pt in from the left edge to `to` of the width, above the keyboard, held
    /// there for `hold` seconds before it lets go.
    @MainActor
    private func edgeSwipe(_ app: XCUIApplication, to: CGFloat, velocity: CGFloat, hold: TimeInterval) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let window = app.windows.firstMatch.frame
        let y = window.height * 0.3
        origin.withOffset(CGVector(dx: 1, dy: y))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: window.width * to, dy: y)),
                   withVelocity: XCUIGestureVelocity(rawValue: velocity), thenHoldForDuration: hold)
    }

    @MainActor
    private func keyboardUp(_ app: XCUIApplication) -> Bool {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return false }
        let frame = keyboard.frame
        return frame.height > 1 && frame.minY < app.windows.firstMatch.frame.maxY - 1
    }

    @MainActor
    private func waitForKeyboard(_ app: XCUIApplication, timeout: TimeInterval = 6) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !keyboardUp(app), Date() < deadline { pause(0.1) }
        return keyboardUp(app)
    }

    /// A fresh simulator covers its first letter keyboard with the slide-to-type tip.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.3), button.isHittable {
                button.tap()
                pause(0.6)
                return
            }
        }
    }

    // MARK: The trace

    /// The trace file's path, from the probe's `file=`.
    @MainActor
    static func traceFile(_ probe: XCUIElement) -> String? {
        guard let value = probe.value as? String,
              let token = value.split(separator: " ").first(where: { $0.hasPrefix("file=") }) else { return nil }
        return token.dropFirst("file=".count).replacingOccurrences(of: "%20", with: " ")
    }

    static func lines(_ file: String) -> [Substring] {
        ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").split(separator: "\n")
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
