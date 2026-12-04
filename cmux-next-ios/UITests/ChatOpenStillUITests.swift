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
/// Run: `cmux-next-ios-sim.sh test ui=ChatOpenStillUITests video`.
final class ChatOpenStillUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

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
            row.tap()
            opens.append(measure(app, "stress \(round + 1) \(id.replacingOccurrences(of: "workspace.row.", with: ""))"))
            // Every other chat: the keyboard up before leaving it.
            if round % 2 == 1 { _ = raiseKeyboard(app) }
            leave(app)
        }
        // Warm: the first chat again.
        if let first = opened.sorted().first, app.buttons[first].exists, app.buttons[first].isHittable {
            app.buttons[first].tap()
            opens.append(measure(app, "stress warm \(first)"))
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
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.collectionViews["workspaces.list"].firstMatch.waitForExistence(timeout: 30),
                      "the Workspaces list\n\(app.debugDescription)")
        XCTAssertTrue(probe(app).waitForExistence(timeout: 10), "the trace's probe (-cmux-mobile-kbd-pin-trace)")
        return app
    }

    @MainActor
    private func open(_ app: XCUIApplication, row: String, _ name: String) -> Open {
        guard openRow(app, row) else { return Open(name: name + " (row not found)", moves: 0, frames: 0, largest: "-", log: "-") }
        let result = measure(app, name)
        leave(app)
        return result
    }

    /// Taps the row, scrolling the list to it first.
    @MainActor
    private func openRow(_ app: XCUIApplication, _ id: String) -> Bool {
        let row = app.buttons["workspace.row.\(id)"].firstMatch
        let list = app.collectionViews["workspaces.list"].firstMatch
        var tries = 0
        while !(row.exists && row.isHittable), tries < 8 {
            if tries < 4 { list.swipeUp(velocity: .slow) } else { list.swipeDown(velocity: .slow) }
            tries += 1
        }
        guard row.exists, row.isHittable else {
            XCTFail("no row \(id)\n\(app.debugDescription)")
            return false
        }
        row.tap()
        return true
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
            return Open(name: name + " (no chip)", moves: 0, frames: 0, largest: "-", log: "-")
        }
        chip.tap()
        return measure(app, name)
    }

    /// The chat that is opening: waits for its composer, then for the meter's window to pass, and
    /// reads what the trace counted in that time.
    @MainActor
    private func measure(_ app: XCUIApplication, _ name: String) -> Open {
        let before = Reading(probe(app).value as? String ?? "")
        let composer = app.buttons["agentChat.composer.collapsed"].firstMatch
        let shown = composer.waitForExistence(timeout: 10)
        // The meter judges the first 3 s after the chat appears.
        pause(3.2)
        let after = Reading(probe(app).value as? String ?? "")
        attach(app, name)
        let result = Open(name: name + (shown ? "" : " (no composer)"), moves: after.moves - before.moves,
                          frames: after.frames - before.frames, largest: after.largest, log: after.log)
        XCTContext.runActivity(named: "\(result.name): \(result.moves) moves in \(result.frames) frames (largest \(result.largest) pt, \(result.log))") { _ in }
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
        attachTrace(app, label)
        let summary = opens.map { "\($0.name): \($0.moves)/\($0.frames) (max \($0.largest), \($0.log))" }.joined(separator: "\n")
        print("CHAT_OPEN_STILL \(label)\n\(summary)")
        let attachment = XCTAttachment(string: summary)
        attachment.name = "chat-open-still-\(label).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThan(opens.reduce(0) { $0 + $1.frames }, 0, "the trace judged no frame: \(summary)")
        for open in opens {
            XCTAssertEqual(open.moves, 0, "\(open.name): the chat moved on open \(open.moves) times (largest \(open.largest) pt: \(open.log))")
        }
    }

    // MARK: Probe

    /// The probe's counters (`KeyboardPinTrace`: `osm`, `osf`, `osmax`, `oslog`).
    struct Reading {
        var moves = 0
        var frames = 0
        var largest = "-"
        var log = "-"

        init(_ line: String) {
            for pair in line.split(separator: " ") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "osm": moves = Int(kv[1]) ?? 0
                case "osf": frames = Int(kv[1]) ?? 0
                case "osmax": largest = kv[1]
                case "oslog": log = kv[1]
                default: break
                }
            }
        }
    }

    @MainActor
    private func probe(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["debug.kbd-pin"].firstMatch
    }

    /// The app's per-frame trace, from the probe's `file=`.
    @MainActor
    private func attachTrace(_ app: XCUIApplication, _ label: String) {
        let line = probe(app).value as? String ?? ""
        guard let file = line.split(separator: " ").first(where: { $0.hasPrefix("file=") })?.dropFirst(5),
              let trace = try? String(contentsOfFile: String(file).replacingOccurrences(of: "%20", with: " "), encoding: .utf8) else {
            XCTContext.runActivity(named: "trace unreadable (\(line.prefix(200)))") { _ in }
            return
        }
        let attachment = XCTAttachment(string: trace)
        attachment.name = "chat-open-trace-\(label).txt"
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
