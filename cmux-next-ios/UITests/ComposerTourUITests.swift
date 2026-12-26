import XCTest

/// Every state of the agent chat composer, in light and dark, at the default text size and at
/// accessibility sizes: at rest, focused, a short and a long draft, the + menu, the picker, the
/// slash list, attachments, a running turn with and without a draft, a nearly full context
/// window and a new chat. Run it on each iPhone size (`device=`) for the composer's review sheet
/// (see `UIStateCapture.swift`). `testControlsStayInTheCard` is the check behind it: at every text
/// size the row's controls fit the card, side by side, none over another.
final class ComposerTourUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let chat = ["-cmux-mobile-demo", "disclosure-chat"]
    private static let newChat = ["-cmux-mobile-demo", "kbd-chat-empty"]
    private static let ax3 = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    private static let ax5 = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    private static let xxl = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
    /// The demo turn stays open after a send (Stop shows), until stopped.
    private static let holdTurn = ["CMUX_MOBILE_LIST_HOLD_TURN": "1"]
    private static let attach = ["CMUX_MOBILE_DEMO_ATTACH": "image,file,video", "CMUX_MOBILE_DEMO_UPLOAD_BPS": "slow",
                                 "CMUX_MOBILE_DEMO_ATTACH_TEXT": "Here is what I see"]
    private static let short = "Run the link tests"
    private static let long = "Can you run the full link test suite on the phone and the Mac, tell me which ones flake, "
        + "then open a PR that fixes the flakiest one with a regression test and a short write-up of the root cause?"

    @MainActor
    private static func field(_ app: XCUIApplication) -> XCUIElement { app.textViews["chat.composer.field"].firstMatch }

    /// The composer opens out of its collapsed capsule (or is open already, with a draft).
    @MainActor
    private static func open(_ app: XCUIApplication) -> String? {
        let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        if capsule.waitForExistence(timeout: 25) { _ = C.tap(capsule, "composer capsule") }
        return C.steps([
            { C.wait(field(app), "composer field", timeout: 10) },
            { C.wait(app.keyboards.firstMatch, "keyboard", timeout: 10) },
        ])
    }

    @MainActor
    private static func type(_ app: XCUIApplication, _ text: String) -> String? {
        C.steps([{ open(app) }, { field(app).typeText(text); C.pause(0.6); return nil }])
    }

    @MainActor
    private static func rest(_ app: XCUIApplication) -> String? {
        C.wait(app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch, "composer capsule", timeout: 25)
    }

    /// A message sent, its turn still running: the send button is Stop.
    @MainActor
    private static func running(_ app: XCUIApplication, draft: String?) -> String? {
        C.steps([
            { type(app, "Summarize") },
            { C.tap(app.buttons["agentChat.composer.send"].firstMatch, "send") },
            { C.wait(app.buttons["Stop"].firstMatch, "Stop", timeout: 10) },
            { draft.map { text in C.steps([{ open(app) }, { field(app).typeText(text); C.pause(0.6); return nil }]) } ?? nil },
        ])
    }

    @MainActor
    private func scenes(_ g: String, _ size: [String]) -> [Scene] {
        let args = Self.chat + size
        return [
            Scene(group: g, id: "01-rest", args: args, settle: 5) { app in Self.rest(app) },
            Scene(group: g, id: "02-focused", args: args, settle: 5) { app in Self.open(app) },
            Scene(group: g, id: "03-typed", args: args, settle: 5) { app in Self.type(app, Self.short) },
            Scene(group: g, id: "04-long", args: args, settle: 5) { app in Self.type(app, Self.long) },
            Scene(group: g, id: "05-plus-menu", args: args, settle: 5) { app in
                C.steps([{ Self.open(app) }, { C.tap(app.buttons["Add"].firstMatch, "+") }])
            },
            Scene(group: g, id: "06-picker", args: args, settle: 5) { app in
                C.steps([{ Self.open(app) }, { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker") }])
            },
            Scene(group: g, id: "07-slash", args: args, settle: 5) { app in Self.type(app, "/") },
            Scene(group: g, id: "08-attachments", args: args, env: Self.attach, settle: 7) { app in
                C.wait(app.descendants(matching: .any)["attachment.thumb"].firstMatch, "attachments", timeout: 20)
            },
            Scene(group: g, id: "09-running", args: args, env: Self.holdTurn, settle: 5) { app in Self.running(app, draft: nil) },
            Scene(group: g, id: "10-running-draft", args: args, env: Self.holdTurn, settle: 5) { app in
                Self.running(app, draft: "Also check the relay")
            },
            // Effort is its own picker beside the model's (the context meter moved to Session Info).
            Scene(group: g, id: "11-effort", args: args, settle: 5) { app in
                C.steps([{ Self.open(app) }, { C.tap(app.buttons["agentChat.composer.effort"].firstMatch, "effort") }])
            },
            Scene(group: g, id: "12-new-chat", args: Self.newChat + size, settle: 5) { app in Self.rest(app) },
            Scene(group: g, id: "13-new-chat-typed", args: Self.newChat + size, settle: 5) { app in Self.type(app, Self.short) },
            // Turned on its side (the wide unfolded display, a Plus or Max held sideways): the
            // card keeps its row, the draft and Send, over the keyboard.
            Scene(group: g, id: "14-landscape-typed", args: args, settle: 5) { app in
                C.steps([{ Self.type(app, Self.short) }, { XCUIDevice.shared.orientation = .landscapeLeft; C.pause(1.5); return nil }])
            },
        ]
    }

    @MainActor
    func testComposerTour() { capture(scenes("Composer", [])) }

    @MainActor
    func testComposerTourLargeText() { capture(scenes("Composer AX3", Self.ax3)) }

    @MainActor
    func testComposerTourLargestText() {
        capture(scenes("Composer AX5", Self.ax5).filter { ["02-focused", "03-typed", "08-attachments", "10-running-draft"].contains($0.id) })
    }

    /// The agent works and a draft waits: the one trailing button sends it into the turn, marked
    /// with its ring, and no second Stop button sits beside it (Aziz, 2026-12-17: "I dislike this,
    /// I prefer the previous way"). With the draft cleared, the button is Stop again.
    @MainActor
    func testADraftTakesStopsPlace() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in Self.holdTurn { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES"] + Self.chat
        app.launch()
        defer { app.terminate() }
        XCTAssertNil(Self.running(app, draft: "Also check the relay"), "a draft while the turn runs")
        let send = app.buttons["agentChat.composer.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "the trailing button\n\(app.debugDescription)")
        XCTAssertEqual(send.label, "Send", "the trailing button sends the draft")
        XCTAssertFalse(app.buttons["agentChat.composer.stop"].exists, "no Stop beside Send")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Stop'")).count, 0, "no Stop while a draft waits")
        Self.field(app).typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == 'Stop'")).firstMatch.waitForExistence(timeout: 5),
                      "an empty draft gives Stop back\n\(app.debugDescription)")
    }

    /// At each text size, with a draft: the + button, the model and effort pickers (two controls,
    /// Aziz 2026-12-17) and Send sit in the card, inside the screen, none over another; the context
    /// meter is not in the composer (it is in Session Info); and the + menu holds what a message can
    /// carry, Camera always among them, and its commands, never the mode (that is the picker's).
    @MainActor
    func testControlsStayInTheCard() throws {
        for size in [[], Self.xxl, Self.ax3, Self.ax5] {
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES"] + Self.chat + size
            app.launch()
            defer { app.terminate() }
            let name = size.last ?? "default"
            XCTAssertNil(Self.type(app, Self.short), "\(name): a draft in the composer")
            let window = app.windows.firstMatch.frame
            let plus = app.buttons["Add"].firstMatch.frame
            let picker = app.buttons["agentChat.composer.model"].firstMatch.frame
            let effort = app.buttons["agentChat.composer.effort"].firstMatch.frame
            let send = app.buttons["agentChat.composer.send"].firstMatch.frame
            let fieldFrame = Self.field(app).frame
            for (what, frame) in [("+", plus), ("picker", picker), ("effort", effort), ("send", send)] {
                XCTAssertFalse(frame.isEmpty, "\(name): \(what) shows")
                XCTAssertGreaterThanOrEqual(frame.minX, window.minX, "\(name): \(what) inside the screen's left edge")
                XCTAssertLessThanOrEqual(frame.maxX, window.maxX, "\(name): \(what) inside the screen's right edge")
                XCTAssertGreaterThanOrEqual(frame.minY, fieldFrame.maxY - 1, "\(name): \(what) under the draft")
                XCTAssertGreaterThanOrEqual(frame.height, 43.5, "\(name): \(what) keeps a 44 pt target")
            }
            // Side by side on one row; at accessibility sizes the picker takes its own row over it.
            if picker.midY > plus.minY, picker.midY < plus.maxY {
                XCTAssertLessThanOrEqual(plus.maxX, picker.minX + 0.5, "\(name): the picker after +, not over it")
            } else {
                // The picker's 44 pt target pulls in 5 pt above and below (`.padding(.vertical, -5)`
                // in ChatComposer's pickerMenu), so hit frames may touch by that much; its words never do.
                XCTAssertLessThanOrEqual(picker.maxY, plus.minY + 5.5, "\(name): the picker's own row is over the controls")
            }
            if picker.midY > send.minY, picker.midY < send.maxY {
                XCTAssertLessThanOrEqual(picker.maxX, send.minX + 0.5, "\(name): the picker before Send, not under it")
            }
            // Effort is its own control: after the model on its row, or under it on a row of its own.
            if effort.midY > picker.minY, effort.midY < picker.maxY {
                XCTAssertLessThanOrEqual(picker.maxX, effort.minX + 0.5, "\(name): effort after the model, not over it")
                // No capsules or chevrons (Aziz, 2026-12-18): space alone keeps the two apart
                // (`ComposerChip.spacing`, 14 pt).
                XCTAssertGreaterThanOrEqual(effort.minX - picker.maxX, 13.5, "\(name): a clear gap between model and effort")
            } else {
                XCTAssertGreaterThanOrEqual(effort.minY, picker.maxY - 10.5, "\(name): effort under the model, not over it")
            }
            if effort.midY > send.minY, effort.midY < send.maxY {
                XCTAssertLessThanOrEqual(effort.maxX, send.minX + 0.5, "\(name): effort before Send, not under it")
            }
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Context used'")).firstMatch.exists,
                           "\(name): no context meter in the composer (it is in Session Info)")
            XCTAssertTrue(C.tap(app.buttons["Add"].firstMatch, "+") == nil, "\(name): the + menu opens")
            XCTAssertTrue(app.buttons["Photos"].firstMatch.waitForExistence(timeout: 5), "\(name): Photos in the + menu")
            XCTAssertTrue(app.buttons["Files"].firstMatch.exists, "\(name): Files in the + menu")
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Camera'")).firstMatch.exists,
                          "\(name): Camera in the + menu, even on a simulator (off there, saying why)")
            XCTAssertFalse(app.buttons["Permission Mode"].exists, "\(name): no mode in the + menu")
            XCTAssertFalse(app.switches["Plan Mode"].exists, "\(name): no Plan Mode switch in the + menu")
        }
    }
}
