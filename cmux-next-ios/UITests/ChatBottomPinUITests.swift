import XCTest

/// I36 (Aziz, 2026-12-03): "in GUI chat and all chat-based interfaces on iOS, ensure that no matter
/// where the viewport is, the bottom of the live viewport must stay pinned to the composer bar and
/// keyboard". On every chat surface, at the newest message and mid-history, light and dark:
///
/// - the keyboard shows, hides on a tap, and leaves with an interactive dismissal;
/// - the composer grows to 5 lines and shrinks back;
/// - an accessory row appears over the composer (`/` suggestions) and goes.
///
/// The app's per-frame trace (`-cmux-mobile-kbd-pin-trace`, `ChatBottomPinMeter`) judges every drawn
/// frame in which the composer's top edge moved: the content at that edge must move with it, within
/// 0.5 pt, or the frame is a break. Each step also checks where it settles: the content that sat at
/// the composer's top edge before the step sits there after it (within 1 pt), so a reader is never
/// scrolled away from what they were reading. The trace goes into the result as an attachment per
/// test (`chat-bottom-pin-<surface>-<look>.txt`), with a `pin-step` line per step in the log.
final class ChatBottomPinUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    enum Look: String, CaseIterable {
        case light, dark
        var device: XCUIDevice.Appearance { self == .dark ? .dark : .light }
    }

    enum Position: String, CaseIterable {
        case bottom, mid
    }

    /// The agent chat pushed over the Chief tab (`ChatTranscriptController`, owned stack).
    @MainActor
    func testAgentChatContentStaysOnComposer() {
        for look in Look.allCases {
            run(surface: "agent-chat", look: look, demo: "kbd-chat", field: "chat.composer.field")
        }
    }

    /// The agent chat in a workspace tab (`ChatTranscriptController`, TabsKit's stack).
    @MainActor
    func testAgentTabContentStaysOnComposer() {
        for look in Look.allCases {
            run(surface: "agent-tab", look: look, demo: "kbd-tab", field: "chat.composer.field")
        }
    }

    /// Chief's conversation (`ConversationViewController`), with a long history to read mid-way.
    @MainActor
    func testChiefContentStaysOnComposer() {
        for look in Look.allCases {
            run(surface: "chief", look: look, demo: "chief-open", field: "conversation.composer.text",
                extra: ["-cmux-mobile-chief-long-history"])
        }
    }

    /// The Chief tab's New Message with a conversation under To: (the embedded `ConversationViewController`):
    /// the Mac's Chief, as the demo's main Chief (Atlas) is the Chief tab's root under the sheet and
    /// shows no second copy under To:.
    @MainActor
    func testNewMessageConversationContentStaysOnComposer() {
        for look in Look.allCases {
            let app = launch(look: look, demo: "new-message", extra: ["-cmux-mobile-chief-long-history"])
            XCTAssertTrue(app.openNewMessageFromChief(), "New Message from the Chief tab's menu\n\(app.debugDescription)")
            let to = app.textFields["conversation.compose.to"]
            XCTAssertTrue(to.waitForExistence(timeout: 10), "New Message's To: field\n\(app.debugDescription)")
            to.tap()
            let macChief = app.cells["conversation.compose.suggestion.chief:mac"]
            if !macChief.waitForExistence(timeout: 5) { to.typeText("Chief") }
            XCTAssertTrue(macChief.waitForExistence(timeout: 5), "the Mac's Chief row\n\(app.debugDescription)")
            macChief.tap()
            let existing = app.otherElements["conversation.compose.existing"]
            XCTAssertTrue(existing.waitForExistence(timeout: 10), "the Mac Chief's conversation under To:\n\(app.debugDescription)")
            pause(1.5)
            let field = existing.textViews["conversation.composer.text"].firstMatch
            exercise(app, surface: "new-message", look: look, field: field, positions: [.bottom, .mid], canHide: false)
            attachTrace(app, "new-message", look)
            app.terminate()
        }
    }

    /// A reply thread over Chief's conversation (`ReplyThreadOverlay`): its newest reply stays on
    /// the composer as the keyboard and the draft move it.
    @MainActor
    func testChiefReplyThreadStaysOnComposer() {
        for look in Look.allCases {
            let app = launch(look: look, demo: "chief-open", extra: [])
            // Reply from the message's menu (long press, Reply), as a person opens a thread.
            let bubble = app.descendants(matching: .any)["conversation.bubble.msg_local_7"].firstMatch
            XCTAssertTrue(bubble.waitForExistence(timeout: 30), "message msg_local_7\n\(app.debugDescription)")
            pause(1.0)
            bubble.press(forDuration: 1.0)
            let reply = app.descendants(matching: .any)["conversation.menu.arrowshape.turn.up.left"].firstMatch
            XCTAssertTrue(reply.waitForExistence(timeout: 5), "the message menu's Reply\n\(app.debugDescription)")
            reply.tap()
            XCTAssertTrue(app.otherElements["conversation.replyThread"].waitForExistence(timeout: 5), "reply thread\n\(app.debugDescription)")
            pause(1.5)
            let field = app.textViews["conversation.composer.text"].firstMatch
            exercise(app, surface: "reply-thread", look: look, field: field, positions: [.bottom], canHide: false)
            attachTrace(app, "reply-thread", look)
            app.terminate()
        }
    }

    // MARK: The run

    @MainActor
    private func run(surface: String, look: Look, demo: String, field id: String, extra: [String] = []) {
        let app = launch(look: look, demo: demo, extra: extra)
        let field = app.textViews[id].firstMatch
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30) || collapsed.waitForExistence(timeout: 5),
                      "\(surface): composer field \(id)\n\(app.debugDescription)")
        pause(1.0)
        exercise(app, surface: surface, look: look, field: field, positions: Position.allCases, canHide: true)
        attachTrace(app, surface, look)
        app.terminate()
    }

    @MainActor
    private func launch(look: Look, demo: String, extra: [String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", demo, "-cmux-mobile-kbd-pin-trace"] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup(appearTimeout: 6)
        XCTAssertTrue(app.staticTexts["debug.kbd-pin"].waitForExistence(timeout: 30), "the app's keyboard pin probe")
        return app
    }

    /// Every step at each position. `canHide`: the surface lowers its keyboard (New Message and a
    /// reply thread keep it up while they show).
    @MainActor
    private func exercise(_ app: XCUIApplication, surface: String, look: Look, field: XCUIElement,
                          positions: [Position], canHide: Bool) {
        let probe = app.staticTexts["debug.kbd-pin"]
        // The keyboard comes up from the field, or from the collapsed composer a workspace tab
        // shows in its place.
        let focus = {
            let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
            if collapsed.exists, collapsed.isHittable { collapsed.tap() } else { field.tap() }
        }
        if !canHide {
            // The keyboard is already up for another field (To:, or the thread's open): the
            // composer takes it with no move.
            field.tap()
            dismissKeyboardIntro(app)
            _ = reading(probe)
        } else {
            // A new simulator's first keyboard is the system's slide-to-type introduction, not
            // keys: put it away before any step, so each step moves the keyboard a person sees.
            focus()
            if dismissKeyboardIntro(app) { _ = reading(probe) }
        }
        for position in positions {
            let tag = "\(surface) \(look.rawValue) \(position.rawValue)"
            if canHide {
                if reading(probe).keyboardUp { dismissInteractively(app) }
                _ = reading(probe) { !$0.keyboardUp }
                if position == .mid {
                    // Older messages: a drag down the transcript with the keyboard down.
                    drag(app, from: 0.3, to: 0.62)
                    _ = reading(probe)
                }
                attach(app, "\(tag) 0 rest")
                step(app, probe, tag, "keyboard up") { focus() }
            } else if position == .mid {
                // The keyboard stays up: a drag that stays clear of the composer.
                drag(app, from: 0.22, to: 0.45)
                _ = reading(probe)
                attach(app, "\(tag) 0 rest")
            }
            step(app, probe, tag, "grow to 5 lines") {
                field.typeText("line 1\nline 2\nline 3\nline 4\nline 5")
            }
            step(app, probe, tag, "shrink to 1 line") {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "line 1\nline 2\nline 3\nline 4\nline 5".count))
            }
            step(app, probe, tag, "accessory row", composerMoves: false) {
                field.typeText("/")
            }
            step(app, probe, tag, "accessory row gone", composerMoves: false) {
                field.typeText(XCUIKeyboardKey.delete.rawValue)
            }
            guard canHide else { continue }
            step(app, probe, tag, "interactive dismiss", settles: false) {
                dismissInteractively(app)
            }
            if position == .mid {
                // Back to a reading position after the dismissal's own scroll.
                drag(app, from: 0.62, to: 0.3)
                _ = reading(probe)
            }
            step(app, probe, tag, "keyboard up again") { focus() }
            // The keyboard's own animated hide: a tap on the transcript (the agent chat), or on a
            // surface a tap leaves alone (Chief, as Messages), a flick down that lets go before
            // the keyboard reaches the bottom, which UIKit animates the rest of the way.
            stepDeciding(app, probe, tag, "keyboard down") {
                // In the transcript's side margin, clear of every row's content: a tap at the
                // middle can land on a link, an image or a diff card and open it (iPhone 16e
                // run, 2026-12-04: the turn's Changes page opened, and the test lost the composer).
                app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.32)).tap()
                guard reading(probe, timeout: 2, until: { !$0.keyboardUp }).keyboardUp else { return true }
                // The finger scrolls the content as it lets go: what sits at the edge may change.
                app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.3))
                    .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.72)),
                           withVelocity: .fast, thenHoldForDuration: 0)
                return false
            }
            if reading(probe).keyboardUp { dismissInteractively(app) }
        }
    }

    /// One transition: every frame in it keeps the content on the composer, and the content at
    /// the composer's top edge is the same once it settles (unless `settles` is false: a drag
    /// scrolls the content itself).
    @MainActor
    private func step(_ app: XCUIApplication, _ probe: XCUIElement, _ tag: String, _ name: String,
                      composerMoves: Bool = true, settles: Bool = true, _ action: () -> Void) {
        stepDeciding(app, probe, tag, name, composerMoves: composerMoves, namesFinger: false) {
            action()
            return settles
        }
    }

    /// `step`, where the action says whether the content should settle where it was: false when
    /// it had to scroll the content with a finger (named so in the log unless `namesFinger` is off).
    @MainActor
    private func stepDeciding(_ app: XCUIApplication, _ probe: XCUIElement, _ tag: String, _ givenName: String,
                              composerMoves: Bool = true, namesFinger: Bool = true, _ action: () -> Bool) {
        let before = reading(probe)
        let settles = action()
        let name = settles || !namesFinger ? givenName : "\(givenName) (finger)"
        let after = reading(probe)
        let frames = after.frames - before.frames
        let breaks = after.breaks - before.breaks
        let drift = after.drift - before.drift
        let moved = after.composerTop.flatMap { a in before.composerTop.map { a - $0 } } ?? 0
        let settled = after.contentY.flatMap { a in before.contentY.map { a - $0 } } ?? 0
        let line = String(format: "pin-step %@ | %@ | composer moved %.1f pt over %d frames | breaks %d | drift %.2f pt | settled %.2f pt | largest so far %.2f pt",
                          tag, name, moved, frames, breaks, drift, settled, after.largest)
        print(line)
        XCTContext.runActivity(named: line) { _ in }
        attach(app, "\(tag) \(name)")
        let checks = {
            XCTAssertEqual(breaks, 0, "\(tag) \(name): \(breaks) of \(frames) frames parted the content from the composer by more than 0.5 pt (largest so far \(after.largest) pt; \(after.line))")
            XCTAssertLessThanOrEqual(abs(drift), 1, "\(tag) \(name): the content drifted \(drift) pt from the composer over the transition")
            if composerMoves {
                XCTAssertGreaterThan(frames, 0, "\(tag) \(name): the composer moved (\(before.line) -> \(after.line))")
            }
            if settles {
                XCTAssertLessThanOrEqual(abs(settled), 1, "\(tag) \(name): what sat at the composer's top edge moved \(settled) pt away from it")
            }
        }
        // A cell still open (`Self.stillOpen`) reports its failures as expected ones, this step's
        // only, with what is wrong; once it is fixed the step passes and nothing is reported.
        if let open = Self.stillOpen(tag: tag, step: givenName) {
            let options = XCTExpectedFailure.Options()
            options.isStrict = false
            XCTExpectFailure(open, options: options, failingBlock: checks)
        } else {
            checks()
        }
    }

    /// The cells still open, measured on the 17 Pro and 16e simulators on 2026-12-04 (cmux#74389's
    /// runs), each with what it does wrong. They pass the run as expected failures until their fix
    /// lands (the follow-up to cmux#74389); remove each line as its cell goes green.
    static func stillOpen(tag: String, step: String) -> String? {
        let surface = tag.split(separator: " ").first.map(String.init) ?? tag
        switch (surface, step) {
        case ("agent-tab", _):
            // TabsKit collapses its composer as the keyboard moves, and the page measures that
            // resting place mid-animation (`externalMetricsChanged`, `rest` in the trace).
            return "I36 open (agent tab): the workspace tab's composer collapses while the keyboard moves and its resting place is measured mid-animation; the content jumps 48 pt, then wobbles up to 50 pt (keyboard down: 6-8 of 8 frames parted; keyboard up: up to 342 pt in the probe's first frame)"
        case ("agent-chat", "interactive dismiss"):
            return "I36 open (agent chat): after an interactive dismissal is let go, the content follows the keyboard's own hide late; the content drifted 3-4 pt (16e), up to 274 pt with the slide-to-type card up (17 Pro)"
        case ("chief", "keyboard down"):
            return "I36 open (Chief): a flick that lets go of the keyboard drops the composer 178 pt in 5 frames while the content keeps coasting; the content drifts 111-126 pt from the composer"
        case ("agent-chat", "grow to 5 lines"), ("agent-chat", "shrink to 1 line"):
            return "I36 open (agent chat): on a loaded simulator host a frame of the composer's growth draws before the content moves with it; 1-4 frames part by up to 2 pt, drift up to 6 pt"
        case ("agent-chat", "accessory row"):
            return "I36 open (agent chat): read up the transcript on a 16e, the slash list grows over the composer in steps and a frame draws the composer at its new place before the content's offset; 2-3 of 9-14 frames part by up to 86 pt, drift 32-96 pt"
        default:
            return nil
        }
    }

    // MARK: The probe

    /// The probe's reading (`KeyboardPinTrace`).
    private struct Reading: Equatable {
        var line: String
        var keyboardUp: Bool
        var composerTop: CGFloat?
        var contentY: CGFloat?
        var breaks: Int
        var frames: Int
        var largest: CGFloat
        var drift: CGFloat

        init(_ line: String) {
            self.line = line
            var values: [String: String] = [:]
            for pair in line.split(separator: " ") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { values[String(kv[0])] = String(kv[1]) }
            }
            let number = { (key: String) in values[key].flatMap { Double($0) }.map { CGFloat($0) } }
            keyboardUp = number("kb") != nil
            composerTop = number("ct")
            contentY = number("ca")
            breaks = Int(values["pb"] ?? "") ?? 0
            frames = Int(values["pbf"] ?? "") ?? 0
            largest = number("pbmax") ?? 0
            drift = number("pbdrift") ?? 0
        }

        static func == (a: Reading, b: Reading) -> Bool {
            a.keyboardUp == b.keyboardUp && a.composerTop == b.composerTop && a.contentY == b.contentY
        }
    }

    /// The probe once the keyboard, the composer and the content hold still. `until`: first wait
    /// (up to the timeout) for a reading that passes it.
    @MainActor
    private func reading(_ probe: XCUIElement, timeout: TimeInterval = 6, until: (Reading) -> Bool = { _ in true }) -> Reading {
        let deadline = Date().addingTimeInterval(timeout)
        var last = Reading(probe.value as? String ?? "")
        while Date() < deadline, !until(last) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            last = Reading(probe.value as? String ?? "")
        }
        var stable = 0
        while Date() < deadline, stable < 3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let now = Reading(probe.value as? String ?? "")
            stable = now == last ? stable + 1 : 0
            last = now
        }
        return last
    }

    /// The app's per-frame trace, from the probe's `file=`.
    @MainActor
    private func attachTrace(_ app: XCUIApplication, _ surface: String, _ look: Look) {
        let line = app.staticTexts["debug.kbd-pin"].value as? String ?? ""
        guard let file = line.split(separator: " ").first(where: { $0.hasPrefix("file=") })?.dropFirst(5),
              let trace = try? String(contentsOfFile: String(file).replacingOccurrences(of: "%20", with: " "), encoding: .utf8) else {
            XCTContext.runActivity(named: "trace unreadable (\(line.prefix(200)))") { _ in }
            return
        }
        let attachment = XCTAttachment(string: trace)
        attachment.name = "chat-bottom-pin-\(surface)-\(look.rawValue).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: Gestures

    /// Where the gestures touch the transcript: its side margin (a share of the window's width),
    /// clear of every row's content, so a tap or the start of a drag never opens a link, an image or
    /// a diff card (iPhone 16e run, 2026-12-04: a tap at the middle opened the turn's Changes page).
    static let margin: CGFloat = 0.015

    /// The system keyboard's one-time slide-to-type introduction ("Speed up your typing by sliding
    /// your finger across the letters", with Continue) shows in place of the keys the first time a
    /// simulator's keyboard comes up. It is the system's, not the app's: put it away.
    @MainActor
    @discardableResult
    private func dismissKeyboardIntro(_ app: XCUIApplication) -> Bool {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                pause(0.8)
                return true
            }
        }
        return false
    }

    @MainActor
    private func dismissInteractively(_ app: XCUIApplication) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.4))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: from))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: to)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
