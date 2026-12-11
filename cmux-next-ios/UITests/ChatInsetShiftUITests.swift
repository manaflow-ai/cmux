import UIKit
import XCTest

/// Chat-zero lane S1: the paths that can move an agent chat's rows with no finger on them and that
/// the scroll bench never drives (its audit rows B1 to B4, C12 and A5): the keyboard, the composer's
/// own height, the tab grid's zoom, another tab, the background, and a chat shorter than its page.
///
/// It measures, it does not gate: each step prints one `INSET_SHIFT` line with what the app's own
/// meters counted between the step's start and its end, on a workspace tab's chat from the stress
/// Mac (a long history and one turn after another, so rows arrive during every step):
///
/// - `pin`: frames in which the composer's top edge moved and the content at that edge did not
///   move with it (`ChatBottomPinMeter`, as drawn);
/// - `shift`: frames the chat's own shift recorder counted (`ChatShiftRecorder`: the reader's row
///   moved with nothing explaining it, rows on screen pushed apart, a move drawn as an animation);
/// - `place`: one-step moves the transcript's controller made unasked (a following chat landed at
///   once, a reader's offset clamped, the stack's resting place measured again);
/// - `rest`, `open`, `snaps`: the newest row moving in its page with nothing moving it, while the
///   chat stands and while it opens, and follow steps too large for a frame;
/// - `reader`: the reader's row and where it is under the header before and after.
///
/// Run: `cmux-next-ios-sim.sh test ui=ChatInsetShiftUITests/testTabBack` (one scenario a launch).
final class ChatInsetShiftUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    override func tearDown() {
        attachTrace()
        tracePath = nil
    }

    private var tracePath: String?
    private var scenario = "-"
    private var lines: [String] = []

    enum Position: String, CaseIterable { case bottom, mid }

    // MARK: Scenarios

    /// B2: the keyboard shows and hides while a turn streams, at the newest row and two screens up.
    @MainActor func testKbdStream() { kbdStream(arm: "today", switches: [:]) }

    /// B1: the composer grows by lines, an attachment and the slash list while a turn streams.
    @MainActor func testCompose() { compose(arm: "today", switches: [:]) }

    /// C12: another tab for a few seconds (turns arrive meanwhile) and back.
    @MainActor func testTabBack() { away(arm: "today", switches: [:], name: "tabback") { app in self.tabAway(app) } }

    /// B3 and C12: the tab grid for a few seconds and back into the chat's card.
    @MainActor func testGridBack() { away(arm: "today", switches: [:], name: "gridback") { app in self.gridAway(app) } }

    /// C12: the Home screen for a few seconds and back.
    @MainActor func testBackgroundBack() { away(arm: "today", switches: [:], name: "bgback") { app in self.backgroundAway(app) } }

    /// B4: a chat shorter than its page (it sits on the stack): the keyboard, the composer, the grid.
    @MainActor func testShortHead() { shortChat(arm: "today", switches: [:]) }

    /// The same scenarios with lane S1's fixes on (`chat.restRead=settled`).
    @MainActor func testKbdStreamFix() { kbdStream(arm: "fix", switches: Self.fix) }
    @MainActor func testComposeFix() { compose(arm: "fix", switches: Self.fix) }
    @MainActor func testTabBackFix() { away(arm: "fix", switches: Self.fix, name: "tabback") { app in self.tabAway(app) } }
    @MainActor func testGridBackFix() { away(arm: "fix", switches: Self.fix, name: "gridback") { app in self.gridAway(app) } }
    @MainActor func testBackgroundBackFix() { away(arm: "fix", switches: Self.fix, name: "bgback") { app in self.backgroundAway(app) } }
    @MainActor func testShortHeadFix() { shortChat(arm: "fix", switches: Self.fix) }

    /// The switches the fix arm turns on (developer switches; each default is today's behavior).
    static let fix: [String: String] = [:]

    @MainActor
    private func kbdStream(arm: String, switches: [String: String]) {
        scenario = "kbd \(arm)"
        let app = launch(history: 60, stream: true, switches: switches)
        defer { finish(app) }
        guard openChat(app) else { return }
        for position in Position.allCases {
            place(app, position)
            step(app, position, "keyboard up") { self.raiseKeyboard(app) }
            step(app, position, "keyboard up, 3 s of the stream") { self.pause(3) }
            step(app, position, "keyboard down (tap)") { self.lowerKeyboard(app) }
            step(app, position, "keyboard up again") { self.raiseKeyboard(app) }
            step(app, position, "keyboard down (drag)") { self.dismissInteractively(app) }
            step(app, position, "at rest 3 s") { self.pause(3) }
        }
    }

    @MainActor
    private func compose(arm: String, switches: [String: String]) {
        scenario = "compose \(arm)"
        let app = launch(history: 60, stream: true, switches: switches)
        defer { finish(app) }
        guard openChat(app) else { return }
        for position in Position.allCases {
            place(app, position)
            raiseKeyboard(app)
            let field = app.textViews["chat.composer.field"].firstMatch
            guard field.waitForExistence(timeout: 5) else {
                note(position, "no composer field")
                continue
            }
            step(app, position, "grow to 3 lines") { field.typeText("line 1\nline 2\nline 3") }
            step(app, position, "attachment chip") {
                UIPasteboard.general.image = Self.sampleImage()
                field.tap()
                let paste = app.menuItems["Paste"].firstMatch
                if paste.waitForExistence(timeout: 4) {
                    paste.tap()
                    _ = app.descendants(matching: .any)["attachment.thumb"].firstMatch.waitForExistence(timeout: 5)
                } else {
                    self.note(position, "attachment chip: no Paste in the edit menu (not reached)")
                }
            }
            step(app, position, "shrink to 1 line") {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "line 1\nline 2\nline 3".count))
            }
            step(app, position, "slash list") { field.typeText("/") }
            step(app, position, "slash list gone") { field.typeText(XCUIKeyboardKey.delete.rawValue) }
            step(app, position, "keyboard down (tap)") { self.lowerKeyboard(app) }
        }
    }

    @MainActor
    private func away(arm: String, switches: [String: String], name: String, _ leaveAndReturn: @escaping (XCUIApplication) -> Void) {
        scenario = "\(name) \(arm)"
        let app = launch(history: 60, stream: true, switches: switches)
        defer { finish(app) }
        guard openChat(app) else { return }
        for position in Position.allCases {
            place(app, position)
            for round in 1...2 {
                step(app, position, "away 6 s and back, round \(round)") {
                    leaveAndReturn(app)
                    _ = app.buttons["agentChat.composer.collapsed"].firstMatch.waitForExistence(timeout: 10)
                    self.pause(3.2)
                }
            }
            // The same with the keyboard up when leaving.
            if raiseKeyboard(app) {
                step(app, position, "keyboard up, away 6 s and back") {
                    leaveAndReturn(app)
                    self.pause(3.2)
                }
                lowerKeyboard(app)
            }
        }
    }

    @MainActor
    private func shortChat(arm: String, switches: [String: String]) {
        scenario = "shorthead \(arm)"
        let app = launch(history: 1, stream: false, switches: switches)
        defer { finish(app) }
        let before = read(app)
        guard openChat(app) else { return }
        pause(3.2)
        report(.bottom, "open (the page's insets land)", before, read(app))
        step(app, .bottom, "keyboard up") { self.raiseKeyboard(app) }
        let field = app.textViews["chat.composer.field"].firstMatch
        if field.waitForExistence(timeout: 5) {
            step(app, .bottom, "grow to 5 lines") { field.typeText("line 1\nline 2\nline 3\nline 4\nline 5") }
            step(app, .bottom, "shrink to 1 line") {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "line 1\nline 2\nline 3\nline 4\nline 5".count))
            }
        }
        step(app, .bottom, "keyboard down (tap)") { self.lowerKeyboard(app) }
        step(app, .bottom, "grid 3 s and back") {
            self.gridAway(app, seconds: 3)
            self.pause(3.2)
        }
        step(app, .bottom, "tab away 3 s and back") {
            self.tabAway(app, seconds: 3)
            self.pause(3.2)
        }
        step(app, .bottom, "landscape and back") {
            XCUIDevice.shared.orientation = .landscapeLeft
            self.pause(2)
            XCUIDevice.shared.orientation = .portrait
            self.pause(2)
        }
    }

    // MARK: Leaving and coming back

    @MainActor
    private func tabAway(_ app: XCUIApplication, seconds: TimeInterval = 6) {
        let chips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.t-stress'"))
        guard chips.count >= 2 else {
            note(.bottom, "tab away: \(chips.count) tab chips (not reached)")
            return
        }
        let chat = chips.element(boundBy: 0), other = chips.element(boundBy: 1)
        if other.isHittable { other.tap() } else { note(.bottom, "tab away: the other chip is not hittable") }
        pause(seconds)
        if chat.isHittable { chat.tap() } else { note(.bottom, "tab away: the chat's chip is not hittable") }
    }

    @MainActor
    private func gridAway(_ app: XCUIApplication, seconds: TimeInterval = 6) {
        let tabs = app.buttons["Tabs"].firstMatch
        guard tabs.waitForExistence(timeout: 5), tabs.isHittable else {
            note(.bottom, "grid: no Tabs button (not reached)")
            return
        }
        tabs.tap()
        pause(seconds)
        let card = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'")).firstMatch
        if card.waitForExistence(timeout: 5), card.isHittable {
            card.tap()
        } else {
            note(.bottom, "grid: no card to tap")
            let done = app.buttons["tabs.overview.done"].firstMatch
            if done.exists { done.tap() }
        }
    }

    @MainActor
    private func backgroundAway(_ app: XCUIApplication, seconds: TimeInterval = 6) {
        XCUIDevice.shared.press(.home)
        pause(seconds)
        app.activate()
        _ = app.wait(for: .runningForeground, timeout: 10)
    }

    // MARK: The chat and the reader's place

    @MainActor
    private func launch(history: Int, stream: Bool, switches: [String: String]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "3"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_HISTORY"] = "\(history)"
        app.launchEnvironment["CMUX_MOBILE_STRESS_STREAM"] = stream ? "1" : "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_TABS"] = "2"
        // The chat's shift recorder runs (it posts what the probe sums).
        app.launchEnvironment["CMUX_MOBILE_CHAT_SHIFTS"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", "dark", "-cmux-mobile-kbd-pin-trace",
                                "-devswitch.stress.mockAgents", "on"]
        for (name, value) in switches.sorted(by: { $0.key < $1.key }) { app.launchArguments += ["-devswitch.\(name)", value] }
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.collectionViews["workspaces.list"].firstMatch.waitForExistence(timeout: 30),
                      "the Workspaces list\n\(app.debugDescription)")
        XCTAssertTrue(probe(app).waitForExistence(timeout: 10), "the trace's probe (-cmux-mobile-kbd-pin-trace)")
        tracePath = read(app).text("file").map { $0.replacingOccurrences(of: "%20", with: " ") }
        return app
    }

    /// Opens the first stress workspace's chat and waits for its rows.
    @MainActor
    private func openChat(_ app: XCUIApplication) -> Bool {
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.ws-stress'")).firstMatch
        guard row.waitForExistence(timeout: 20), row.isHittable else {
            XCTFail("no stress workspace row (CMUX_MOBILE_STRESS_MOCK)\n\(app.debugDescription)")
            return false
        }
        row.tap()
        let composer = app.buttons["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 15), "the chat's composer\n\(app.debugDescription)")
        // The first tab is the chat this suite reads.
        let chip = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.t-stress'")).element(boundBy: 0)
        if chip.waitForExistence(timeout: 5), chip.isHittable { chip.tap() }
        pause(4)
        if dismissKeyboardIntroIfShown(app) { pause(1) }
        return true
    }

    /// At the newest row (Jump to bottom when it shows), or about two screens up the transcript.
    @MainActor
    private func place(_ app: XCUIApplication, _ position: Position) {
        if read(app).keyboardUp { lowerKeyboard(app) }
        let jump = app.buttons["Jump to bottom"].firstMatch
        if jump.exists, jump.isHittable {
            jump.tap()
            pause(2)
        }
        guard position == .mid else { return }
        for _ in 0..<6 {
            app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.3))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.62)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        pause(1.5)
    }

    @MainActor
    @discardableResult
    private func raiseKeyboard(_ app: XCUIApplication) -> Bool {
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        let field = app.textViews["chat.composer.field"].firstMatch
        if collapsed.waitForExistence(timeout: 3), collapsed.isHittable { collapsed.tap() } else if field.exists, field.isHittable { field.tap() }
        let up = app.keyboards.firstMatch.waitForExistence(timeout: 4)
        pause(1.2)
        if dismissKeyboardIntroIfShown(app) { pause(1) }
        return up
    }

    /// A tap in the transcript's side margin, clear of every row's content.
    @MainActor
    private func lowerKeyboard(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.3)).tap()
        pause(1.5)
        if read(app).keyboardUp { dismissInteractively(app) }
    }

    @MainActor
    private func dismissInteractively(_ app: XCUIApplication) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.4))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        pause(1.5)
    }

    /// The system keyboard's one-time slide-to-type card, in place of the keys on a new simulator.
    @MainActor
    private func dismissKeyboardIntroIfShown(_ app: XCUIApplication) -> Bool {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.exists, button.isHittable {
                button.tap()
                return true
            }
        }
        return false
    }

    static let margin: CGFloat = 0.015

    // MARK: Steps

    @MainActor
    private func step(_ app: XCUIApplication, _ position: Position, _ name: String, _ action: () -> Void) {
        let before = read(app)
        action()
        pause(0.6)
        report(position, name, before, read(app))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "\(scenario) \(position.rawValue) \(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func report(_ position: Position, _ name: String, _ a: Reading, _ b: Reading) {
        func d(_ key: String, _ index: Int = 0) -> Double { b.number(key, index) - a.number(key, index) }
        let composer = (b.value("ct") ?? 0) - (a.value("ct") ?? 0)
        var parts = ["INSET_SHIFT \(scenario) | \(position.rawValue) | \(name)"]
        parts.append(String(format: "composer %+.0f pt", composer))
        parts.append(String(format: "pin frames %.0f breaks %.0f largest %.1f drift %+.1f", d("pbf"), d("pb"), b.number("pbmax"), d("pbdrift")))
        parts.append(String(format: "shift frames %.0f pt %.0f apart %.0f pt %.0f anim %.0f events %.0f checked %.0f",
                            d("sh"), d("sh", 1), d("shin"), d("shin", 1), d("shan"), d("she"), d("shck")))
        parts.append(String(format: "place land %.0f pt %.0f room %.0f pt %.0f clamp %.0f pt %.0f rest %.0f pt %.0f hidden %.0f writes %.0f",
                            d("pl"), d("pl", 1), d("pl", 2), d("pl", 3), d("pl", 4), d("pl", 5), d("pl", 6), d("pl", 7), d("pl", 8), d("plw")))
        parts.append(String(format: "rest moves %.0f of %.0f largest %@", d("rsm"), d("rsf"), b.text("rsmax") ?? "-"))
        parts.append(String(format: "open moves %.0f of %.0f largest %@", d("osm"), d("osf"), b.text("osmax") ?? "-"))
        parts.append(String(format: "snaps %.0f fit %.0f", d("fss"), d("fit")))
        parts.append("reader \(a.text("rr") ?? "-") -> \(b.text("rr") ?? "-")")
        parts.append(String(format: "edge %+.1f", (b.value("ca") ?? 0) - (a.value("ca") ?? 0)))
        if d("she") > 0 { parts.append("last \(b.text("shlog") ?? "-")") }
        let line = parts.joined(separator: " | ")
        print(line)
        lines.append(line)
        XCTContext.runActivity(named: line) { _ in }
    }

    @MainActor
    private func note(_ position: Position, _ text: String) {
        let line = "INSET_SHIFT \(scenario) | \(position.rawValue) | note | \(text)"
        print(line)
        lines.append(line)
    }

    @MainActor
    private func finish(_ app: XCUIApplication) {
        let summary = XCTAttachment(string: lines.joined(separator: "\n"))
        summary.name = "inset-shift-\(scenario.replacingOccurrences(of: " ", with: "-")).txt"
        summary.lifetime = .keepAlways
        add(summary)
        XCTAssertFalse(lines.isEmpty, "no step was measured")
        app.terminate()
    }

    // MARK: The probe

    @MainActor
    private func probe(_ app: XCUIApplication) -> XCUIElement { app.staticTexts["debug.kbd-pin"] }

    @MainActor
    private func read(_ app: XCUIApplication) -> Reading { Reading(probe(app).value as? String ?? "") }

    /// The probe's line as `key=value` pairs (`KeyboardPinTrace`).
    struct Reading {
        private var values: [String: String] = [:]

        init(_ line: String) {
            for pair in line.split(separator: " ") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { values[kv[0]] = kv[1] }
            }
        }

        func text(_ key: String) -> String? { values[key] }
        func value(_ key: String) -> Double? { values[key].flatMap(Double.init) }
        /// A counter, or the `index`th of a comma-separated list of them; 0 when the probe has none.
        func number(_ key: String, _ index: Int = 0) -> Double {
            guard let parts = values[key]?.split(separator: ","), parts.count > index else { return 0 }
            return Double(parts[index]) ?? 0
        }
        var keyboardUp: Bool { value("kb") != nil }
    }

    private func attachTrace() {
        guard let tracePath, let trace = try? String(contentsOfFile: tracePath, encoding: .utf8) else { return }
        // The whole trace is one line a frame: the events and the frames around them are what a reader needs.
        let kept = trace.split(separator: "\n").filter { $0.contains(" ev=") }.suffix(4000).joined(separator: "\n")
        let attachment = XCTAttachment(string: kept)
        attachment.name = "inset-shift-events-\(scenario.replacingOccurrences(of: " ", with: "-")).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        let whole = XCTAttachment(string: String(trace.suffix(6_000_000)))
        whole.name = "inset-shift-trace-\(scenario.replacingOccurrences(of: " ", with: "-")).txt"
        whole.lifetime = .keepAlways
        add(whole)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func sampleImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }
}
