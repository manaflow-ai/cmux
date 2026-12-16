import XCTest

/// T28 (Aziz, 2026-12-04): "Scrollbar (aka scroll thumb) doesn't go all the way to the bottom of
/// composer area (maybe at top too?) i.e. the defined edges are too big at baseline. Though this may
/// need care with when it expands/collapses and when focus is on it and the built-in keyboard rises
/// up."
///
/// On every surface with a composer under its scroll view, light and dark, the thumb UIKit draws
/// runs from the chrome's bottom edge to the composer's top edge, as in Messages and ChatGPT
/// (`ScrollIndicatorEdges`): with the content at its bottom the thumb ends at the composer's top
/// edge, at rest, with the keyboard up, with the composer grown to five lines and shrunk back, and
/// with the keyboard down again; with the content at its top the thumb starts at the bar's bottom
/// edge. UIKit keeps a few points of its own between the thumb and the ends of its track
/// (`uikitEnd`); nothing more may sit between them.
///
/// The app's probe (`-cmux-mobile-kbd-pin-trace` with `-cmux-mobile-scroll-indicator-probe`, which
/// flashes the indicator every frame so UIKit lays the thumb out and the recording shows it) reads
/// the thumb, the chrome's bottom edge and the composer's top edge as drawn, every frame. Its meter
/// (`ScrollIndicatorEdgeMeter`) judges every frame in which the content rests at an end, the
/// keyboard's and the composer's animations included: the gap may not change by more than
/// `ride` there, or the thumb lagged the composer.
final class ComposerScrollIndicatorUITests: XCTestCase {
    /// The most UIKit keeps between the thumb and the end of its track, in points.
    static let uikitEnd: CGFloat = 6
    /// How far the gap may change between frames at an end over a whole run (a thumb that rides
    /// the composer's animation keeps it, give or take a pixel).
    static let ride: CGFloat = 1.5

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

    /// The agent chat pushed over the Chief tab (`ChatTranscriptController`, owned stack, navigation bar).
    @MainActor
    func testAgentChatThumbRunsFromBarToComposer() {
        for look in Look.allCases {
            run(surface: "agent-chat", look: look, demo: "kbd-chat", field: "chat.composer.field")
        }
    }

    /// The agent chat in a workspace tab (`ChatTranscriptController`, TabsKit's stack and chrome):
    /// the surface of Aziz's recording.
    @MainActor
    func testAgentTabThumbRunsFromBarToComposer() {
        for look in Look.allCases {
            run(surface: "agent-tab", look: look, demo: "kbd-tab", field: "chat.composer.field")
        }
    }

    /// Chief's conversation (`ConversationViewController`, the Chief tab's root), with a long history.
    /// Each look first leaves the phone keeping a short transcript (a launch without the long
    /// history), so the launch shows those kept messages and then the server's longer page replaces
    /// them, as a relaunch does: the transcript still rests on the newest message. It stayed on old
    /// history when that page landed before the root was first on screen (2026-12-06).
    @MainActor
    func testChiefThumbRunsFromHeaderToComposer() {
        for look in Look.allCases {
            keepShortChiefTranscript(look: look)
            run(surface: "chief", look: look, demo: "chief-open", field: "conversation.composer.text",
                extra: ["-cmux-mobile-chief-long-history"] + Self.appIndicator)
        }
    }

    /// The app keeps a developer switch a launch named, so the launch that wants the app's own
    /// indicator names it too.
    static let appIndicator = ["-devswitch.conversation.knob", "app"]

    /// The same with the system's indicator (`devswitch.conversation.knob` at `system`): the
    /// app's own and UIKit's run on one track.
    @MainActor
    func testChiefSystemThumbRunsFromHeaderToComposer() {
        for look in Look.allCases {
            keepShortChiefTranscript(look: look)
            run(surface: "chief", look: look, demo: "chief-open", field: "conversation.composer.text",
                extra: ["-cmux-mobile-chief-long-history", "-devswitch.conversation.knob", "system"])
        }
        // The switch back where it ships, for whatever test runs next on this simulator.
        launch(look: .light, demo: "chief-open", extra: Self.appIndicator).terminate()
    }

    /// Opens Chief with its short history and leaves it in the background, so the phone keeps those
    /// messages (`ConversationTranscriptCache`, written a second after the page and as the app leaves).
    @MainActor
    private func keepShortChiefTranscript(look: Look) {
        let app = launch(look: look, demo: "chief-open", extra: [])
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 30), "Chief's root\n\(app.debugDescription)")
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "kept")], timeout: 2.5)
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackground, timeout: 10)
        app.terminate()
    }

    /// The terminal tab (`TerminalViewController`): its scrollback, when the demo shell has more
    /// than a screen of it.
    @MainActor
    func testTerminalThumbRunsFromToolbarToComposer() throws {
        let app = launch(look: .dark, demo: "ws-terminal-idle", extra: [])
        defer { app.terminate() }
        let probe = app.staticTexts["debug.kbd-pin"]
        let first = reading(probe, timeout: 12) { $0.at != nil }
        guard first.at != "short", first.at != nil else {
            attach(app, "terminal dark rest (no scrollback)")
            throw XCTSkip("the demo shell's scrollback fits the screen, so UIKit draws no indicator: \(first.indicatorLine)")
        }
        check(app, probe, "terminal dark", "rest", edge: .bottom)
        scrollToTop(app, probe, tag: "terminal dark")
        check(app, probe, "terminal dark", "top", edge: .top)
        checkMeter(probe, tag: "terminal dark")
    }

    // MARK: The run

    enum Edge { case top, bottom }

    @MainActor
    private func run(surface: String, look: Look, demo: String, field id: String, extra: [String] = []) {
        let app = launch(look: look, demo: demo, extra: extra)
        defer { app.terminate() }
        let tag = "\(surface) \(look.rawValue)"
        let probe = app.staticTexts["debug.kbd-pin"]
        let field = app.textViews[id].firstMatch
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30) || collapsed.waitForExistence(timeout: 5),
                      "\(tag): composer field \(id)\n\(app.debugDescription)")
        let focus = {
            if collapsed.exists, collapsed.isHittable { collapsed.tap() } else { field.tap() }
        }
        // The chat lands on its newest turn: the content at its bottom.
        _ = reading(probe, timeout: 15) { $0.at == "bottom" && $0.thumb != nil }
        check(app, probe, tag, "1 rest", edge: .bottom)

        focus()
        if dismissKeyboardIntro(app) { focus() }
        _ = reading(probe, timeout: 8) { $0.keyboardUp && $0.at == "bottom" }
        check(app, probe, tag, "2 keyboard up", edge: .bottom)

        field.typeText("line 1\nline 2\nline 3\nline 4\nline 5")
        check(app, probe, tag, "3 grown to 5 lines", edge: .bottom)

        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "line 1\nline 2\nline 3\nline 4\nline 5".count))
        check(app, probe, tag, "4 shrunk to 1 line", edge: .bottom)

        // The keyboard's own hide: a tap in the transcript's side margin (the agent chat), else an
        // interactive dismissal (Chief keeps the keyboard on a tap, as Messages).
        app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.32)).tap()
        if reading(probe, timeout: 2, until: { !$0.keyboardUp }).keyboardUp { dismissInteractively(app) }
        _ = reading(probe, timeout: 8) { !$0.keyboardUp }
        if reading(probe).at != "bottom" { jumpToBottom(app, probe) }
        check(app, probe, tag, "5 keyboard down", edge: .bottom)

        scrollToTop(app, probe, tag: tag)
        check(app, probe, tag, "6 top", edge: .top)

        checkMeter(probe, tag: tag)
        attachTrace(app, surface, look)
    }

    /// The thumb's end against the edge it runs to, once the screen holds still.
    @MainActor
    private func check(_ app: XCUIApplication, _ probe: XCUIElement, _ tag: String, _ step: String, edge: Edge) {
        let now = reading(probe)
        attach(app, "\(tag) \(step)")
        let line = "indicator \(tag) | \(step) | \(now.indicatorLine)"
        print(line)
        XCTContext.runActivity(named: line) { _ in }
        guard let thumb = now.thumb, let edges = now.edges else {
            XCTFail("\(tag) \(step): no thumb or no edges on screen (\(now.indicatorLine))")
            return
        }
        switch edge {
        case .bottom:
            XCTAssertEqual(now.at, "bottom", "\(tag) \(step): the content rests at its bottom (\(now.indicatorLine))")
            let gap = edges.composerTop - thumb.maxY
            XCTAssertGreaterThanOrEqual(gap, -0.5, "\(tag) \(step): the thumb runs past the composer's top edge by \(-gap) pt (\(now.indicatorLine))")
            XCTAssertLessThanOrEqual(gap, Self.uikitEnd, "\(tag) \(step): the thumb stops \(gap) pt above the composer's top edge (\(now.indicatorLine))")
        case .top:
            XCTAssertEqual(now.at, "top", "\(tag) \(step): the content rests at its top (\(now.indicatorLine))")
            let gap = thumb.minY - edges.chromeBottom
            XCTAssertGreaterThanOrEqual(gap, -0.5, "\(tag) \(step): the thumb starts \(-gap) pt under the bar (\(now.indicatorLine))")
            XCTAssertLessThanOrEqual(gap, Self.uikitEnd, "\(tag) \(step): the thumb starts \(gap) pt below the bar's bottom edge (\(now.indicatorLine))")
        }
    }

    /// Every frame at an end over the run: the gap stays within UIKit's end and changes by no more
    /// than `ride` (the keyboard's and the composer's animations included).
    @MainActor
    private func checkMeter(_ probe: XCUIElement, tag: String) {
        let now = reading(probe)
        let line = "indicator-meter \(tag) | \(now.meterLine)"
        print(line)
        XCTContext.runActivity(named: line) { _ in }
        XCTAssertGreaterThan(now.bottomFrames, 0, "\(tag): frames with the content at its bottom (\(now.meterLine))")
        if now.bottomFrames > 0 {
            XCTAssertGreaterThanOrEqual(now.bottomLow, -0.5, "\(tag): a frame drew the thumb past the composer (\(now.meterLine))")
            XCTAssertLessThanOrEqual(now.bottomHigh, Self.uikitEnd, "\(tag): a frame drew the thumb short of the composer (\(now.meterLine))")
            XCTAssertLessThanOrEqual(now.bottomHigh - now.bottomLow, Self.ride, "\(tag): the thumb lagged the composer (\(now.meterLine))")
        }
        XCTAssertGreaterThan(now.topFrames, 0, "\(tag): frames with the content at its top (\(now.meterLine))")
        if now.topFrames > 0 {
            XCTAssertGreaterThanOrEqual(now.topLow, -0.5, "\(tag): a frame drew the thumb under the bar (\(now.meterLine))")
            XCTAssertLessThanOrEqual(now.topHigh, Self.uikitEnd, "\(tag): a frame drew the thumb short of the bar (\(now.meterLine))")
            XCTAssertLessThanOrEqual(now.topHigh - now.topLow, Self.ride, "\(tag): the thumb's top moved against the bar (\(now.meterLine))")
        }
    }

    @MainActor
    private func launch(look: Look, demo: String, extra: [String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The probe reads the thumb UIKit draws: the agent chat shows the system's (`pages`), not
        // the one cmux draws (`ChatIndicatorMode.app`), which runs on the same insets.
        app.launchEnvironment["CMUX_MOBILE_CHAT_INDICATOR"] = "pages"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", demo, "-cmux-mobile-kbd-pin-trace",
                                "-cmux-mobile-scroll-indicator-probe"] + extra
        app.launch()
        app.passFirstRunSetup(appearTimeout: 6)
        XCTAssertTrue(app.staticTexts["debug.kbd-pin"].waitForExistence(timeout: 30), "the app's keyboard pin probe")
        return app
    }

    // MARK: Gestures

    /// The transcript's side margin (a share of the window's width), clear of every row's content.
    static let margin: CGFloat = 0.015

    /// Flicks down the transcript until the content rests at its top.
    @MainActor
    private func scrollToTop(_ app: XCUIApplication, _ probe: XCUIElement, tag: String) {
        for _ in 0..<24 {
            if reading(probe, timeout: 2).at == "top" { return }
            app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.22))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.7)),
                       withVelocity: .fast, thenHoldForDuration: 0)
        }
        _ = reading(probe, timeout: 4) { $0.at == "top" }
    }

    /// Back to the newest turn after the keyboard's hide scrolled the content: Jump to bottom where
    /// the surface has it, else flicks up the transcript, clear of the composer.
    @MainActor
    private func jumpToBottom(_ app: XCUIApplication, _ probe: XCUIElement) {
        let jump = app.buttons["Jump to bottom"].firstMatch
        if jump.exists, jump.isHittable { jump.tap() }
        if reading(probe, timeout: 4, until: { $0.at == "bottom" }).at == "bottom" { return }
        for _ in 0..<24 {
            app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.62))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.18)),
                       withVelocity: .fast, thenHoldForDuration: 0)
            if reading(probe, timeout: 2).at == "bottom" { return }
        }
    }

    @MainActor
    private func dismissInteractively(_ app: XCUIApplication) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.4))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    /// The system keyboard's one-time slide-to-type introduction on a new simulator.
    @MainActor
    @discardableResult
    private func dismissKeyboardIntro(_ app: XCUIApplication) -> Bool {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                RunLoop.current.run(until: Date().addingTimeInterval(0.8))
                return true
            }
        }
        return false
    }

    // MARK: The probe

    /// The probe's reading (`KeyboardPinTrace.indicatorReading`, `ScrollIndicatorEdgeMeter.summary`).
    struct Reading: Equatable {
        var line: String
        var keyboardUp: Bool
        var thumb: (minY: CGFloat, maxY: CGFloat)?
        var edges: (chromeBottom: CGFloat, composerTop: CGFloat)?
        var at: String?
        var bottomFrames: Int
        var bottomLow: CGFloat
        var bottomHigh: CGFloat
        var topFrames: Int
        var topLow: CGFloat
        var topHigh: CGFloat
        var values: [String: String]

        init(_ line: String) {
            self.line = line
            var values: [String: String] = [:]
            for pair in line.split(separator: " ") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { values[String(kv[0])] = String(kv[1]) }
            }
            self.values = values
            let numbers = { (key: String) -> [CGFloat] in
                (values[key] ?? "").split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
            }
            let number = { (key: String) -> CGFloat in numbers(key).first ?? .nan }
            keyboardUp = values["kb"].map { $0 != "-" } ?? false
            let thumb = numbers("ith")
            self.thumb = thumb.count >= 2 ? (thumb[0], thumb[1]) : nil
            let edges = numbers("ie")
            self.edges = edges.count == 2 ? (edges[0], edges[1]) : nil
            at = values["iat"]
            bottomFrames = Int(values["ibf"] ?? "") ?? 0
            bottomLow = number("ibl")
            bottomHigh = number("ibh")
            topFrames = Int(values["itf"] ?? "") ?? 0
            topLow = number("itl")
            topHigh = number("itx")
        }

        /// What a step logs: the thumb, the edges and what sets the track.
        var indicatorLine: String {
            ["ith", "ie", "iat", "ivi", "iaa", "isa", "isf", "kb", "ct"].map { "\($0)=\(values[$0] ?? "-")" }.joined(separator: " ")
        }

        var meterLine: String {
            ["ibf", "ibl", "ibh", "itf", "itl", "itx", "iglog"].map { "\($0)=\(values[$0] ?? "-")" }.joined(separator: " ")
        }

        static func == (a: Reading, b: Reading) -> Bool {
            a.keyboardUp == b.keyboardUp && a.at == b.at && a.values["ith"] == b.values["ith"] && a.values["ie"] == b.values["ie"]
        }
    }

    /// The probe once the thumb, the edges and the keyboard hold still. `until`: first wait (up to
    /// the timeout) for a reading that passes it.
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
            return
        }
        let attachment = XCTAttachment(string: trace)
        attachment.name = "scroll-indicator-\(surface)-\(look.rawValue).txt"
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
}
