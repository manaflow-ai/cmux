import QuartzCore
import XCTest

/// A measurement, not a gate (scripts/measure/ios-keyboard-motion.sh). For
/// each keyboard surface, with the app's keyboard-pin trace on
/// (`-cmux-mobile-kbd-pin-trace`: the keyboard, the focused field and the
/// content behind it as drawn, every display frame), it shows and hides the
/// keyboard by tap or the key row, then dismisses it by dragging. Separate
/// trials take the first edit with the keyboard up and the first app event
/// following a keyboard transition.
///
/// Every step is marked as `kbm-mark <CACurrentMediaTime> <surface>
/// <method>.<direction>.<round>`; the trace's `epoch=` line is the app's
/// CACurrentMediaTime at its t=0 (one clock on one host), so the analyzer
/// (scripts/measure/ios_keyboard_motion.py) cuts the trace at the marks. The
/// trace and marks are attached per surface.
///
/// Between steps the test only sleeps: no accessibility query runs while the
/// keyboard moves, so the frames it measures are the app's own.
final class KeyboardMotionBenchUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    /// How a surface shows and hides its keyboard.
    private struct Surface {
        var name: String
        var arguments: [String]
        var environment: [String: String] = [:]
        /// The element a tap focuses.
        var field: (XCUIApplication) -> XCUIElement
        /// The key row's keyboard key (shows and hides), if the surface has one.
        var key: ((XCUIApplication) -> XCUIElement)?
        /// A tap that hides the keyboard; nil: the key row's key hides it.
        var hideByTap: ((XCUIApplication) -> Void)?
        /// Ready to show the keyboard (e.g. pull the search field out).
        var ready: (XCUIApplication) throws -> Void = { _ in }
        /// The keyboard's keys reach a text view we can watch.
        var types = true
    }

    private static let base = ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-kbd-pin-trace", "-cmux-mobile-keyboard-motion-bench"]

    @MainActor
    func testTerminalShell() throws {
        try bench(Surface(
            name: "terminal",
            arguments: ["-cmux-mobile-demo", "ws-terminal-idle"],
            field: { $0.textViews["terminal.composer.field"] },
            key: { $0.buttons["terminal.key.keyboard"] }))
    }

    @MainActor
    func testTerminalFullScreenApp() throws {
        try benchAlternateScreen(name: "terminal-vim", program: "vim")
    }

    @MainActor
    func testTerminalAgentIdle() throws {
        try benchAlternateScreen(name: "terminal-agent-idle", program: "agent")
    }

    @MainActor
    func testTerminalAgentStreaming() throws {
        try benchAlternateScreen(name: "terminal-agent-stream", program: "agent-stream")
    }

    @MainActor
    private func benchAlternateScreen(name: String, program: String) throws {
        try bench(Surface(
            name: name,
            arguments: ["-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoEmbedded", "-CmuxMobileTerminalDemoMac",
                        "-CmuxMobileTerminalDemoPhases", "keyboardbench",
                        "-CmuxMobileTerminalKeyboardBench", program],
            field: { $0.textViews["terminal.composer.field"] },
            key: { $0.buttons["terminal.key.keyboard"] },
            ready: { app in
                let note = app.staticTexts["debug.terminal-demo"]
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "tui.ready"), object: note)
                guard XCTWaiter.wait(for: [ready], timeout: 40) == .completed else {
                    throw BenchError.missingFixture(note.exists ? note.label : "no demo probe")
                }
            }))
    }

    private enum BenchError: Error {
        case missingFixture(String)
    }

    @MainActor
    func testAgentChatComposer() throws {
        try bench(Surface(
            name: "chat",
            arguments: ["-cmux-mobile-demo", "kbd-chat"],
            // The demo opens on a question card, which folds the composer into "Reply to Claude"
            // (ComposerGrowUpUITests): a tap on that button is the tap that shows the keyboard.
            field: { app in
                let text = app.textViews["chat.composer.field"]
                return text.exists ? text : app.buttons["Reply to Claude"].firstMatch
            },
            hideByTap: { $0.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap() }))
    }

    @MainActor
    func testChiefComposer() throws {
        try bench(Surface(
            name: "chief",
            arguments: ["-cmux-mobile-demo", "chief-open"],
            field: { $0.textViews["conversation.composer.text"] },
            hideByTap: { $0.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap() }))
    }

    /// The Workspaces list's pull-down search (WorkspacesListUITests).
    @MainActor
    func testSearchField() throws {
        try bench(Surface(
            name: "search",
            arguments: ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"],
            field: { $0.searchFields.firstMatch },
            hideByTap: { app in
                let close = app.buttons.matching(NSPredicate(format: "label ==[c] 'Cancel' OR label ==[c] 'Close' OR identifier ==[c] 'Cancel'")).firstMatch
                if close.exists { close.tap() } else { app.searchFields.firstMatch.buttons.firstMatch.tap() }
            },
            ready: { app in
                let choose = app.scrollViews["setup.teams.choose"]
                if choose.waitForExistence(timeout: 3) { app.buttons["Manaflow"].tap() }
                guard !app.searchFields.firstMatch.exists || !app.searchFields.firstMatch.isHittable else { return }
                let list = app.collectionViews["workspaces.list"]
                guard list.waitForExistence(timeout: 20) else { return }
                list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
                    .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
                _ = app.searchFields.firstMatch.waitForExistence(timeout: 5)
            }))
    }

    // MARK: - The run

    @MainActor
    private func bench(_ surface: Surface) throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (k, v) in surface.environment { app.launchEnvironment[k] = v }
        app.launchArguments += Self.base + surface.arguments
        app.launch()

        let probe = app.staticTexts["debug.kbd-pin"]
        guard probe.waitForExistence(timeout: 30) else {
            XCTFail("\(surface.name): the keyboard pin probe (-cmux-mobile-kbd-pin-trace) was missing")
            return
        }
        try surface.ready(app)
        let field = surface.field(app)
        guard field.waitForExistence(timeout: 30) else {
            XCTFail("\(surface.name): no field to focus\n\(app.debugDescription)")
            dumpTrace(surface, probe)
            return
        }
        // Clear the simulator's one-time QuickPath introduction before taking marks.
        if !keyboardUp(app) { field.tap() }
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable { button.tap(); break }
        }
        if keyboardUp(app) { hide(surface, app, method: "setup") }
        settle()
        attach(app, "\(surface.name)-rest")
        mark(surface, "rest.rest.0")
        settle()

        var notes: [String] = []
        // By tap: a tap on the field shows it, the surface's tap (or its key) hides it.
        for round in 0..<5 {
            try showByTap(surface, app, round: round, method: "tap")
            if round == 0 { attach(app, "\(surface.name)-shown") }
            mark(surface, "tap.hide.\(round)")
            if let tap = surface.hideByTap { tap(app) } else { surface.key?(app).tap() }
            settle()
            if keyboardUp(app) {
                notes.append("tap.hide.\(round): the tap left the keyboard up")
                hide(surface, app, method: "reset")
            }
        }
        // By the key row's keyboard key.
        if let key = surface.key {
            for round in 0..<5 {
                try surface.ready(app)
                mark(surface, "key.show.\(round)")
                key(app).tap()
                settle()
                if !keyboardUp(app) { notes.append("key.show.\(round): no keyboard") }
                mark(surface, "key.hide.\(round)")
                key(app).tap()
                settle()
                if keyboardUp(app) {
                    notes.append("key.hide.\(round): the key left the keyboard up")
                    hide(surface, app, method: "reset")
                }
            }
        }
        // Interactive dismissal: drag the content down.
        for round in 0..<3 {
            try showByTap(surface, app, round: round, method: "drag")
            mark(surface, "drag.drag.\(round)")
            dragDown(app)
            settle()
            if keyboardUp(app) {
                notes.append("drag.drag.\(round): the drag left the keyboard up")
                hide(surface, app, method: "reset")
            }
        }
        // The floor: the same inputs with no keyboard move, so the harness's own
        // delay between two inputs is measured apart from the keyboard.
        if keyboardUp(app) { hide(surface, app, method: "reset") }
        settle()
        for round in 0..<10 {
            // Hide floor: the scroll that follows a hide, twice, keyboard down.
            try surface.ready(app)
            mark(surface, "floor.hide.\(round)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                .press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.46)))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                .press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.46)))
            settle()
        }
        if surface.types {
            try showByTap(surface, app, round: 0, method: "floorsetup")
            for round in 0..<10 {
                // First accepted edit when the keyboard is already up.
                mark(surface, "typing.show.\(round)")
                app.typeText("a")
                settle()
                mark(surface, "cleanup.show.\(round)")
                app.typeText(XCUIKeyboardKey.delete.rawValue)
                settle()
            }
            if keyboardUp(app) { hide(surface, app, method: "reset") }
            settle()
        }
        // Time to interactive: the next input right behind each move.
        for round in 0..<10 {
            try surface.ready(app)
            mark(surface, "tti.show.\(round)")
            surface.field(app).tap()
            if surface.types {
                // XCUITest types once the app is idle: the key lands when the app takes it.
                app.typeText("a")
                settle()
                app.typeText(XCUIKeyboardKey.delete.rawValue)
            }
            settle()
            mark(surface, "tti.hide.\(round)")
            if let tap = surface.hideByTap { tap(app) } else { surface.key?(app).tap() }
            // A short scroll of the content, right behind it.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                .press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.46)))
            settle()
            if keyboardUp(app) { hide(surface, app, method: "reset") }
        }
        mark(surface, "end.end.0")
        settle(0.5)
        attach(app, "\(surface.name)-end")
        for note in notes { XCTContext.runActivity(named: note) { _ in } }
        log("kbm-notes \(surface.name) \(notes.isEmpty ? "-" : notes.joined(separator: "; "))")
        dumpTrace(surface, probe)
    }

    @MainActor
    private func showByTap(_ surface: Surface, _ app: XCUIApplication, round: Int, method: String) throws {
        try surface.ready(app)
        mark(surface, "\(method).show.\(round)")
        surface.field(app).tap()
        settle()
        if !keyboardUp(app) {
            log("kbm-notes \(surface.name) \(method).show.\(round): no keyboard after the tap")
        }
    }

    /// Hides the keyboard by whatever works, outside the measured steps.
    @MainActor
    private func hide(_ surface: Surface, _ app: XCUIApplication, method: String) {
        mark(surface, "\(method).hide.0")
        if let key = surface.key, key(app).exists { key(app).tap() } else if let tap = surface.hideByTap { tap(app) }
        settle()
        if keyboardUp(app) {
            dragDown(app)
            settle()
        }
    }

    @MainActor
    private func dragDown(_ app: XCUIApplication) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.4))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    @MainActor
    private func keyboardUp(_ app: XCUIApplication) -> Bool {
        app.keyboards.firstMatch.exists
    }

    /// Long enough for the keyboard's animation, our motion after it, and a
    /// still stretch before the next step; nothing queries the app meanwhile.
    private func settle(_ seconds: TimeInterval = 1.6) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func mark(_ surface: Surface, _ label: String) {
        log(String(format: "kbm-mark %.6f %@ %@", CACurrentMediaTime(), surface.name, label))
    }

    /// The marks and notes, printed and kept: dumpTrace attaches them as kbm-marks-SURFACE.txt, since the
    /// simulator step's console export (ui-console.txt) can come back empty.
    private var logged: [String] = []

    private func log(_ line: String) {
        print(line)
        logged.append(line)
    }

    @MainActor
    private func dumpTrace(_ surface: Surface, _ probe: XCUIElement) {
        let line = probe.value as? String ?? ""
        let path = line.split(separator: " ").first { $0.hasPrefix("file=") }
            .map { String($0.dropFirst(5)).replacingOccurrences(of: "%20", with: " ") }
        guard let path, let trace = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("kbm-trace-missing \(surface.name) \(path ?? "-")")
            XCTFail("\(surface.name): the trace file is unreadable (\(path ?? "no file= on the probe"))")
            return
        }
        let attachment = XCTAttachment(string: trace)
        attachment.name = "kbm-trace-\(surface.name).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        let marks = XCTAttachment(string: logged.joined(separator: "\n") + "\n")
        marks.name = "kbm-marks-\(surface.name).txt"
        marks.lifetime = .keepAlways
        add(marks)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
