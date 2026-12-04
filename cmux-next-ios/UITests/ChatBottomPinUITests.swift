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

    /// The agent chat pushed from Home (`ChatTranscriptController`, owned stack).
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

    /// Home's New Message with a conversation under To: (the embedded `ConversationViewController`).
    @MainActor
    func testNewMessageConversationContentStaysOnComposer() {
        for look in Look.allCases {
            let app = launch(look: look, demo: "new-message", extra: ["-cmux-mobile-chief-long-history"])
            let compose = app.buttons["home.compose"]
            XCTAssertTrue(compose.waitForExistence(timeout: 30), "compose button\n\(app.debugDescription)")
            _ = app.buttons["home.row.conv-builder"].waitForExistence(timeout: 10)
            compose.tap()
            let to = app.textFields["conversation.compose.to"]
            XCTAssertTrue(to.waitForExistence(timeout: 10), "New Message's To: field\n\(app.debugDescription)")
            to.tap()
            let atlas = app.cells["conversation.compose.suggestion.chief:cloud"]
            if !atlas.waitForExistence(timeout: 5) { to.typeText("Atlas") }
            XCTAssertTrue(atlas.waitForExistence(timeout: 5), "Atlas row\n\(app.debugDescription)")
            atlas.tap()
            let existing = app.otherElements["conversation.compose.existing"]
            XCTAssertTrue(existing.waitForExistence(timeout: 10), "Atlas's conversation under To:\n\(app.debugDescription)")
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
            _ = reading(probe)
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
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32)).tap()
                guard reading(probe, timeout: 2, until: { !$0.keyboardUp }).keyboardUp else { return true }
                // The finger scrolls the content as it lets go: what sits at the edge may change.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                    .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72)),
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
        XCTAssertEqual(breaks, 0, "\(tag) \(name): \(breaks) of \(frames) frames parted the content from the composer by more than 0.5 pt (largest so far \(after.largest) pt; \(after.line))")
        XCTAssertLessThanOrEqual(abs(drift), 1, "\(tag) \(name): the content drifted \(drift) pt from the composer over the transition")
        if composerMoves {
            XCTAssertGreaterThan(frames, 0, "\(tag) \(name): the composer moved (\(before.line) -> \(after.line))")
        }
        if settles {
            XCTAssertLessThanOrEqual(abs(settled), 1, "\(tag) \(name): what sat at the composer's top edge moved \(settled) pt away from it")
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

    @MainActor
    private func dismissInteractively(_ app: XCUIApplication) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)),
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
