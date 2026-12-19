import XCTest

/// One tap on an attach menu's Photo Library (the agent chat's Photos) opens the system photo picker, on a fresh
/// launch, so the lazy picker (`lazyPhotosPicker`) is not built yet. Aziz, 2026-12-18: "Clicking Photo Library on a
/// menu still doesn't work unless I double click it": on the terminal composer's attach menu the row lit up, the menu
/// stayed open and the picker came only with a second tap.
///
/// Each case taps the row once and reads the app's trace (`-cmux-mobile-sheet-trace`, `SheetSlideTrace` and its touch
/// lines): the menu must leave the screen and the picker's sheet start within 2 s of the finger lifting off the row,
/// and the picker's own chrome must show. On iOS 27.2, before the fix, the terminal's touch lifted with no gesture
/// recognizer left on it (`touch ended ... view=_UIContextMenuView ... grs=[]`) and the menu stayed.
final class PhotoLibraryOneTapUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    /// Seconds from the first touch on a menu row lifting to the menu leaving the screen and to the next
    /// presentation (the picker), read from the trace: `touch began ... _UIContextMenuCell`, its `touch ended`,
    /// `ep=N gone` for the menu's episode and the next `start vc=` that is not a menu.
    static func read(_ trace: String) -> (menuGone: Double?, presented: Double?) {
        func time(_ line: Substring) -> Double? {
            line.split(separator: " ").first.flatMap { $0.hasPrefix("t=") ? Double($0.dropFirst(2)) : nil }
        }
        let lines = trace.split(separator: "\n")
        guard let touch = lines.firstIndex(where: { $0.contains("touch began") && $0.contains("_UIContextMenuCell") }),
              let lifted = lines[touch...].first(where: { $0.contains("touch ended") || $0.contains("touch cancelled") }),
              let up = time(lifted) else { return (nil, nil) }
        let menu = lines.last { $0.contains(" start ") && $0.contains("ContextMenu") }
            .flatMap { $0.split(separator: " ").first { $0.hasPrefix("ep=") } }
        let gone = lines.first { line in
            guard let at = time(line), at >= up - 0.2, let menu else { return false }
            return line.hasSuffix("\(menu) gone")
        }.flatMap(time)
        let presented = lines.first { line in
            guard let at = time(line), at >= up - 0.2 else { return false }
            return line.contains(" start ") && !line.contains("ContextMenu")
        }.flatMap(time)
        return (gone.map { max(0, $0 - up) }, presented.map { max(0, $0 - up) })
    }

    @MainActor
    func launch(_ args: [String], env: [String: String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = .dark
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", "dark",
                                "-cmux-mobile-sheet-trace"] + args
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        return app
    }

    @MainActor
    func traceText(_ app: XCUIApplication) -> String {
        let probe = app.staticTexts["debug.sheet-trace"].firstMatch
        guard probe.waitForExistence(timeout: 3), let value = probe.value as? String,
              let file = value.split(separator: " ").first(where: { $0.hasPrefix("file=") })?.dropFirst(5),
              let text = try? String(contentsOfFile: String(file).replacingOccurrences(of: "%20", with: " "), encoding: .utf8)
        else { return "(no sheet trace)" }
        return text
    }

    /// Taps `row` once (or holds it for `hold` seconds) and checks the picker opened from that one touch. A miss
    /// says how long the menu stayed and whether a second tap opened the picker; the trace and a frame are attached.
    @MainActor
    func tapOnce(_ app: XCUIApplication, row: String, id: String, hold: Double = 0) {
        let item = app.buttons[row].firstMatch
        guard item.waitForExistence(timeout: 10) else { return XCTFail("\(id): no \(row) in the menu") }
        C.pause(0.8)
        let point = item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        if hold > 0 { point.press(forDuration: hold) } else { point.tap() }
        C.pause(2.5)
        let chrome = PhotosPickerFirstTapUITests.pickerChrome(app)
        let reading = Self.read(traceText(app))
        let opened = (reading.presented.map { $0 <= 2 } ?? false) && chrome.waitForExistence(timeout: 5)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "one-tap~~\(id)~~\(opened ? "opened" : "missed")"
        shot.lifetime = .keepAlways
        add(shot)
        var second = "-"
        if !opened, reading.presented == nil, app.buttons[row].firstMatch.exists {
            app.buttons[row].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            second = chrome.waitForExistence(timeout: 5) ? "yes" : "no"
        }
        let trace = XCTAttachment(string: traceText(app))
        trace.name = "sheet-trace~~\(id)"
        trace.lifetime = .keepAlways
        add(trace)
        func seconds(_ value: Double?) -> String { value.map { String(format: "%.2f s", $0) } ?? "never" }
        XCTAssertTrue(opened, "\(id): one touch on \(row) did not open the photo picker within 2 s (menu left after "
                      + "\(seconds(reading.menuGone)), picker started after \(seconds(reading.presented)); "
                      + "a second tap opened it: \(second))")
    }

    @MainActor
    func terminal(_ scene: String, env: [String: String] = [:], hold: Double = 0, id: String) {
        let app = launch(["-cmux-mobile-demo", scene], env: env)
        C.pause(7)
        pickTeamIfAsked(app)
        if let miss = C.tap(C.any(app, "terminal.composer.attach"), "attach") { return XCTFail("\(id): \(miss)") }
        tapOnce(app, row: "Photo Library", id: id, hold: hold)
        app.terminate()
    }

    /// The terminal tab, keyboard down, empty composer: the report's page.
    @MainActor func testTerminal() { terminal("ws-terminal-idle", id: "terminal") }
    /// The same row held for 0.6 s: before the fix a held touch was dropped too.
    @MainActor func testTerminalHeld() { terminal("ws-terminal-idle", hold: 0.6, id: "terminal-held") }
    /// The keyboard up, a draft and Control armed.
    @MainActor func testTerminalKeyboardUp() { terminal("ws-terminal-armed", id: "terminal-keyboard") }
    /// The mock Mac's agents at work behind the menu (`CMUX_MOBILE_MOCK_AGENTS_TICK`, where the build has it).
    @MainActor func testTerminalWhileAgentsWork() {
        terminal("ws-terminal-idle", env: ["CMUX_MOBILE_MOCK_AGENTS_TICK": "1"], id: "terminal-agents-working")
    }

    /// New Task's attach menu › Photo Library.
    @MainActor
    func testNewTaskAttachMenu() {
        let app = launch(["-cmux-mobile-tab", "workspaces", "-cmux-mobile-fresh-task-setup", "-cmux-mobile-no-restore"], env: [:])
        C.pause(6)
        pickTeamIfAsked(app)
        let miss = C.steps([
            { C.tap(C.any(app, "workspaces.newTask"), "New Task button") },
            { C.any(app, "taskComposer.prompt").waitForExistence(timeout: 10) ? nil : "composer did not open" },
            { let next = app.buttons["Continue"].firstMatch
              if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
              return nil },
            { C.tap(C.any(app, "taskComposer.attach"), "attach") },
        ])
        if let miss { return XCTFail("new-task: \(miss)") }
        tapOnce(app, row: "Photo Library", id: "new-task")
        app.terminate()
    }

    /// The agent chat's + menu › Photos.
    @MainActor
    func testAgentChatPlusMenu() {
        let app = launch(["-cmux-mobile-demo", "disclosure-chat"], env: [:])
        C.pause(6)
        pickTeamIfAsked(app)
        let miss = C.steps([
            { C.wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
            { let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
              if bar.waitForExistence(timeout: 10) { _ = C.tap(bar, "composer bar") }
              return C.tap(app.buttons["Add"].firstMatch, "+ menu") },
        ])
        if let miss { return XCTFail("agent-chat: \(miss)") }
        tapOnce(app, row: "Photos", id: "agent-chat")
        app.terminate()
    }
}
