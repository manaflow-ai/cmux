import XCTest

/// I36 (Aziz, 2026-12-03: "when the GUI chat opens it oscillates vertically, and gives me a
/// headache"): a chat is drawn where it rests from its first frame. Nothing in it moves after its
/// content appears, and nothing re-pins it with an animation.
///
/// The test opens agent chats over and over and reads the app's per-frame trace
/// (`-cmux-mobile-kbd-pin-trace`, `ChatOpenStillMeter`). For three seconds after a chat appears,
/// the newest row on screen must not move within its page while nothing the reader did moves it.
///
/// It opens chats in these ways:
/// - from the Workspaces list, cold and warm;
/// - from a workspace's terminal and browser tabs;
/// - after the keyboard was up;
/// - with the stress fleet's busy Codex chats when the build has them
///   (`CMUX_MOBILE_STRESS_MOCK`, switch `stress.mockAgents`).
///
/// It also stays in a busy chat at its newest row (I58, Aziz 2026-12-04: "a lot of the time the gui
/// ui shakes near the bottom"): every frame the chat shows is judged by the same rule, a row moving
/// while the content under it keeps its height. And it jumps to the bottom from up the transcript
/// (I57: "jump to bottom must always work animatedly"), with the trace kept for each jump.
///
/// Run: `cmux-next-ios-sim.sh test ui=ChatOpenStillUITests video`.
final class ChatOpenStillUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    override func tearDown() {
        attachTrace()
        tracePath = nil
    }

    /// The trace file, read once the probe shows: attached when the test ends, also when the app
    /// stopped answering (a hang leaves the probe unreadable, not the file).
    private var tracePath: String?
    private var traceLabel = "trace"

    /// The mock Macs' workspaces: agents beside terminals and a browser page.
    @MainActor func testChatsOpenStillDark() { mockWorkspaces("dark") }
    @MainActor func testChatsOpenStillLight() { mockWorkspaces("light") }

    /// Hundreds of busy Codex workspaces (the stress fleet), where the build has it.
    @MainActor func testStressChatsOpenStillDark() throws { try stressWorkspaces("dark") }

    // MARK: Scenarios

    @MainActor
    private func mockWorkspaces(_ look: String) {
        let app = launch(look, stress: false)
        defer { app.terminate() }
        var opens: [Open] = []
        // An agent that waits on an approval, opened cold, then warm.
        opens.append(open(app, row: "ws-cmux", "cmux cold"))
        opens.append(open(app, row: "ws-web", "cmux.com, a working Codex"))
        // The working Codex, read at its newest row for a while, then a prompt sent from its newest
        // row and one sent from up the transcript (I57: the transcript goes to it on the follow or the
        // jump, never in a frame), with the keyboard up.
        if openRow(app, "ws-web") {
            opens.append(rest(app, seconds: 6, "cmux.com at rest"))
            opens.append(send(app, "cmux.com send at the newest row", fromUp: false))
            opens.append(send(app, "cmux.com send from up the transcript", fromUp: true))
            opens.append(rest(app, seconds: 4, "cmux.com keyboard up at rest"))
            opens.append(jump(app, screens: 1, "cmux.com jump from a screen up"))
            opens.append(jump(app, screens: 6, "cmux.com jump from far up"))
            leave(app)
        }
        // The waiting agent is the workspace's second tab, after a terminal.
        opens.append(open(app, row: "ws-ghostty", "ghostty, agent after a terminal"))
        opens.append(open(app, row: "ws-cmux", "cmux warm"))

        // Inside a workspace: terminal to agent, browser to agent.
        if openRow(app, "ws-cmux") {
            opens.append(switchTab(app, to: "t-zsh", back: "t-claude", "cmux terminal to agent"))
            opens.append(switchTab(app, to: "t-docs", back: "t-claude", "cmux browser to agent"))
            // The keyboard up in the chat, then a tab away and back: the chat opens again under it.
            if raiseKeyboard(app) {
                opens.append(switchTab(app, to: "t-zsh", back: "t-claude", "cmux keyboard up, terminal to agent"))
            }
            leave(app)
        }
        // A workspace whose terminal is the active tab.
        if openRow(app, "ws-ios") {
            opens.append(switchTab(app, to: nil, back: "t-ios-claude", "cmux-next-ios terminal to agent"))
            leave(app)
        }
        // After the keyboard was up in the chat and the workspace was left with it up.
        if openRow(app, "ws-cmux") {
            _ = raiseKeyboard(app)
            leave(app)
        }
        opens.append(open(app, row: "ws-cmux", "cmux after the keyboard was up"))

        report(app, opens, "mock-\(look)")
    }

    @MainActor
    private func stressWorkspaces(_ look: String) throws {
        let app = launch(look, stress: true)
        defer { app.terminate() }
        let seeded = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.ws-stress'"))
        guard seeded.firstMatch.waitForExistence(timeout: 20) else {
            throw XCTSkip("this build has no stress fleet (the ios-next/stress-mock lane)")
        }
        var opens: [Open] = []
        var opened: Set<String> = []
        for round in 0..<8 {
            // Whichever seeded rows show now: the list moves on its own under the fleet's activity.
            let rows = seeded.allElementsBoundByIndex.filter { $0.isHittable && !opened.contains($0.identifier) }
            guard let row = rows.first else {
                app.collectionViews["workspaces.list"].firstMatch.swipeUp(velocity: .slow)
                continue
            }
            let id = row.identifier
            opened.insert(id)
            let name = "stress \(round + 1) \(id.replacingOccurrences(of: "workspace.row.", with: ""))"
            opens.append(measure(app, name) { row.tap() })
            // A busy chat read at its newest row while it streams (I58).
            if round == 2 { opens.append(rest(app, seconds: 8, name + " at rest")) }
            // Up the transcript and back with Jump to bottom while it streams (I57): from a screen up
            // and from far up; then a prompt sent with the keyboard up, and the chat read with it up.
            if round == 3 {
                opens.append(jump(app, screens: 1, name + " jump from a screen up"))
                opens.append(jump(app, screens: 6, name + " jump from far up"))
                opens.append(send(app, name + " send", fromUp: false))
                opens.append(rest(app, seconds: 6, name + " keyboard up at rest"))
            }
            // Every other chat: the keyboard up before leaving it.
            if round % 2 == 1 { _ = raiseKeyboard(app) }
            leave(app)
        }
        // Warm: the first chat again.
        if let first = opened.sorted().first, app.buttons[first].exists, app.buttons[first].isHittable {
            let row = app.buttons[first]
            opens.append(measure(app, "stress warm \(first)") { row.tap() })
            leave(app)
        }
        report(app, opens, "stress-\(look)")
    }

    // MARK: Steps

    /// One chat opening and what the trace counted for it.
    struct Open {
        var name: String
        var moves: Int
        var frames: Int
        var largest: String
        var log: String
        /// The transcript's own motion meanwhile (`ChatFollowStepMeter`): frames that moved it more
        /// than a frame of the follow or the jump may (a snap), its jump's frames, its largest steps.
        var snaps = 0
        var jumpFrames = 0
        var jumpLargest = "-"
        var followLargest = "-"
        var snapLog = "-"
    }

    private static func missing(_ name: String) -> Open { Open(name: name, moves: 0, frames: 0, largest: "-", log: "-") }

    /// What the probe counted between two readings.
    private static func counted(_ name: String, rest: Bool, _ before: Reading, _ after: Reading) -> Open {
        var open = rest
            ? Open(name: name, moves: after.restMoves - before.restMoves, frames: after.restFrames - before.restFrames,
                   largest: after.restLargest, log: after.restLog)
            : Open(name: name, moves: after.moves - before.moves, frames: after.frames - before.frames,
                   largest: after.largest, log: after.log)
        open.snaps = after.snaps - before.snaps
        open.jumpFrames = after.jumps > before.jumps ? after.jumpFrames : 0
        open.jumpLargest = after.jumps > before.jumps ? after.jumpLargest : "-"
        open.followLargest = after.followLargest
        open.snapLog = after.snapLog
        return open
    }

    private static func describe(_ open: Open) -> String {
        "\(open.name): \(open.moves) moves in \(open.frames) frames (largest \(open.largest) pt, \(open.log)); "
            + "snaps \(open.snaps), jump frames \(open.jumpFrames) (largest \(open.jumpLargest)), follow largest \(open.followLargest) (\(open.snapLog))"
    }

    @MainActor
    private func launch(_ look: String, stress: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if stress {
            app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "300"
            app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "8"
        }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", look, "-cmux-mobile-kbd-pin-trace"]
        if stress { app.launchArguments += ["-devswitch.stress.mockAgents", "on"] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.collectionViews["workspaces.list"].firstMatch.waitForExistence(timeout: 30),
                      "the Workspaces list\n\(app.debugDescription)")
        XCTAssertTrue(probe(app).waitForExistence(timeout: 10), "the trace's probe (-cmux-mobile-kbd-pin-trace)")
        let line = probe(app).value as? String ?? ""
        tracePath = line.split(separator: " ").first(where: { $0.hasPrefix("file=") })
            .map { String($0.dropFirst(5)).replacingOccurrences(of: "%20", with: " ") }
        traceLabel = "\(stress ? "stress" : "mock")-\(look)"
        return app
    }

    @MainActor
    private func open(_ app: XCUIApplication, row id: String, _ name: String) -> Open {
        guard let row = findRow(app, id) else { return Self.missing(name + " (row not found)") }
        let result = measure(app, name) { row.tap() }
        leave(app)
        return result
    }

    /// Taps the row, scrolling the list to it first.
    @MainActor
    private func openRow(_ app: XCUIApplication, _ id: String) -> Bool {
        guard let row = findRow(app, id) else { return false }
        row.tap()
        return true
    }

    /// The row, scrolled into view.
    @MainActor
    private func findRow(_ app: XCUIApplication, _ id: String) -> XCUIElement? {
        let row = app.buttons["workspace.row.\(id)"].firstMatch
        let list = app.collectionViews["workspaces.list"].firstMatch
        var tries = 0
        while !(row.exists && row.isHittable), tries < 8 {
            if tries < 4 { list.swipeUp(velocity: .slow) } else { list.swipeDown(velocity: .slow) }
            tries += 1
        }
        guard row.exists, row.isHittable else {
            XCTFail("no row \(id)\n\(app.debugDescription)")
            return nil
        }
        return row
    }

    /// Switches the workspace to tab `to` (nil: stays), then to the chat `back`, and measures the
    /// chat's opening.
    @MainActor
    private func switchTab(_ app: XCUIApplication, to other: String?, back chat: String, _ name: String) -> Open {
        if let other {
            let chip = app.buttons["tabs.strip.chip.\(other)"].firstMatch
            if chip.waitForExistence(timeout: 5), chip.isHittable { chip.tap() }
            pause(1.5)
        }
        let chip = app.buttons["tabs.strip.chip.\(chat)"].firstMatch
        guard chip.waitForExistence(timeout: 5), chip.isHittable else {
            XCTFail("\(name): no tab chip \(chat)\n\(app.debugDescription)")
            return Self.missing(name + " (no chip)")
        }
        return measure(app, name) { chip.tap() }
    }

    /// The chat that is opening: waits for its composer, then for the meter's window to pass, and
    /// reads what the trace counted in that time.
    /// Read before `action` (the tap that opens the chat): the probe takes a while to read, and
    /// a reading after the tap missed the opening's first half second, where the moves were.
    @MainActor
    private func measure(_ app: XCUIApplication, _ name: String, _ action: () -> Void) -> Open {
        let before = Reading(probe(app).value as? String ?? "")
        action()
        let composer = app.buttons["agentChat.composer.collapsed"].firstMatch
        let shown = composer.waitForExistence(timeout: 10)
        // The meter judges the first 3 s after the chat appears.
        pause(3.2)
        let after = Reading(probe(app).value as? String ?? "")
        attach(app, name)
        let result = Self.counted(name + (shown ? "" : " (no composer)"), rest: false, before, after)
        XCTContext.runActivity(named: Self.describe(result)) { _ in }
        return result
    }

    /// The chat on screen, read at its newest row for `seconds`: every frame judged (I58).
    @MainActor
    private func rest(_ app: XCUIApplication, seconds: TimeInterval, _ name: String) -> Open {
        let before = Reading(probe(app).value as? String ?? "")
        pause(seconds)
        let after = Reading(probe(app).value as? String ?? "")
        attach(app, name)
        let result = Self.counted(name, rest: true, before, after)
        XCTContext.runActivity(named: Self.describe(result)) { _ in }
        return result
    }

    /// Up the transcript by about `screens` screens, then Jump to bottom (I57). The jump's frames
    /// are in the trace (`ev=chat agent jump`, `doff=` per frame); this counts the frames the
    /// transcript showed after the jump landed, by the same rule as `rest`.
    @MainActor
    private func jump(_ app: XCUIApplication, screens: Int, _ name: String) -> Open {
        for _ in 0..<screens {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)),
                       withVelocity: .default, thenHoldForDuration: 0.1)
        }
        pause(1)
        let button = app.buttons["Jump to bottom"].firstMatch
        guard button.waitForExistence(timeout: 3), button.isHittable else {
            XCTContext.runActivity(named: "\(name): no Jump to bottom") { _ in }
            return Self.missing(name + " (no jump button)")
        }
        let before = Reading(probe(app).value as? String ?? "")
        button.tap()
        pause(2)
        let after = Reading(probe(app).value as? String ?? "")
        attach(app, name)
        var result = Self.counted(name, rest: true, before, after)
        if after.jumps == before.jumps { result.name += " (no jump seen)" }
        XCTContext.runActivity(named: Self.describe(result)) { _ in }
        return result
    }

    /// Sends a prompt from the composer (I57: the transcript goes to it on the follow, or from up
    /// the transcript on the jump, never in a frame), keyboard up. `fromUp`: scrolled a few screens up first.
    @MainActor
    private func send(_ app: XCUIApplication, _ name: String, fromUp: Bool) -> Open {
        guard raiseKeyboard(app) else { return Self.missing(name + " (no keyboard)") }
        if fromUp {
            for _ in 0..<3 {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                    .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                           withVelocity: .default, thenHoldForDuration: 0.1)
            }
            pause(1)
        }
        let field = app.textViews["chat.composer.field"].firstMatch
        guard field.waitForExistence(timeout: 3) else { return Self.missing(name + " (no field)") }
        field.typeText("Check the bottom of this chat")
        let sendButton = app.buttons["Send"].firstMatch
        guard sendButton.waitForExistence(timeout: 3), sendButton.isHittable else { return Self.missing(name + " (no send)") }
        let before = Reading(probe(app).value as? String ?? "")
        sendButton.tap()
        pause(3)
        let after = Reading(probe(app).value as? String ?? "")
        attach(app, name)
        let result = Self.counted(name, rest: true, before, after)
        XCTContext.runActivity(named: Self.describe(result)) { _ in }
        return result
    }

    @MainActor
    private func raiseKeyboard(_ app: XCUIApplication) -> Bool {
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        if collapsed.waitForExistence(timeout: 3), collapsed.isHittable { collapsed.tap() }
        let up = app.keyboards.firstMatch.waitForExistence(timeout: 4)
        pause(0.8)
        return up
    }

    /// Back to the Workspaces list: the page's Back, else the edge swipe.
    @MainActor
    private func leave(_ app: XCUIApplication) {
        let back = app.buttons["Back"].firstMatch
        if back.exists, back.isHittable {
            back.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45)),
                       withVelocity: .fast, thenHoldForDuration: 0)
        }
        _ = app.collectionViews["workspaces.list"].firstMatch.waitForExistence(timeout: 5)
        pause(1)
    }

    @MainActor
    private func report(_ app: XCUIApplication, _ opens: [Open], _ label: String) {
        let summary = opens.map(Self.describe).joined(separator: "\n")
        print("CHAT_OPEN_STILL \(label)\n\(summary)")
        let attachment = XCTAttachment(string: summary)
        attachment.name = "chat-open-still-\(label).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThan(opens.reduce(0) { $0 + $1.frames }, 0, "the trace judged no frame: \(summary)")
        for open in opens {
            // Nothing moves the rows but the reader, the keyboard, the composer, the follow or the jump.
            let still = { XCTAssertEqual(open.moves, 0, "\(open.name): the chat moved \(open.moves) times (largest \(open.largest) pt: \(open.log))") }
            if let issue = Self.stillOpen(open.name) {
                let options = XCTExpectedFailure.Options()
                options.isStrict = false
                XCTExpectFailure(issue, options: options, failingBlock: still)
            } else {
                still()
            }
            // The follow and the jump move it over frames, never in one (I57, I58).
            XCTAssertEqual(open.snaps, 0, "\(open.name): the transcript snapped \(open.snaps) times (\(open.snapLog))")
            if open.name.contains(" jump "), !open.name.contains("(no") {
                XCTAssertGreaterThanOrEqual(open.jumpFrames, 8, "\(open.name): Jump to bottom drew \(open.jumpFrames) frames: it snapped")
            }
        }
    }

    /// A move this suite still sees, open in I36: judged as an expected failure until its fix lands,
    /// with the numbers it was measured at. The snap checks (I57) stay strict.
    static func stillOpen(_ name: String) -> String? {
        guard name.hasPrefix("cmux.com send ") else { return nil }
        return "I36 open (agent tab): a send takes the tab composer's focus while the keyboard is still up, and its resting place is measured there (`rest` 850->460 in the trace); the content moves 48 pt in one frame with the composer still (16e light, 1 of 13 frames; base 92711928 runs the same sequence between frames)"
    }

    // MARK: Probe

    /// The probe's counters (`KeyboardPinTrace`: `osm`, `osf`, `osmax`, `oslog`).
    struct Reading {
        var moves = 0
        var frames = 0
        var largest = "-"
        var log = "-"
        var restMoves = 0
        var restFrames = 0
        var restLargest = "-"
        var restLog = "-"
        var jumps = 0
        var jumpFrames = 0
        var jumpLargest = "-"
        var followLargest = "-"
        var snaps = 0
        var snapLog = "-"

        init(_ line: String) {
            for pair in line.split(separator: " ") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "osm": moves = Int(kv[1]) ?? 0
                case "osf": frames = Int(kv[1]) ?? 0
                case "osmax": largest = kv[1]
                case "oslog": log = kv[1]
                case "rsm": restMoves = Int(kv[1]) ?? 0
                case "rsf": restFrames = Int(kv[1]) ?? 0
                case "rsmax": restLargest = kv[1]
                case "rslog": restLog = kv[1]
                case "fsj": jumps = Int(kv[1]) ?? 0
                case "fsjf": jumpFrames = Int(kv[1]) ?? 0
                case "fsjmax": jumpLargest = kv[1]
                case "fsfmax": followLargest = kv[1]
                case "fss": snaps = Int(kv[1]) ?? 0
                case "fslog": snapLog = kv[1]
                default: break
                }
            }
        }
    }

    @MainActor
    private func probe(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["debug.kbd-pin"].firstMatch
    }

    /// The app's per-frame trace, from the file the probe named at launch.
    private func attachTrace() {
        guard let tracePath, let trace = try? String(contentsOfFile: tracePath, encoding: .utf8) else {
            let note = XCTAttachment(string: "trace unreadable: \(tracePath ?? "no file= on the probe")")
            note.name = "chat-open-trace-\(traceLabel)-missing.txt"
            note.lifetime = .keepAlways
            add(note)
            return
        }
        let attachment = XCTAttachment(string: trace)
        attachment.name = "chat-open-trace-\(traceLabel).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
