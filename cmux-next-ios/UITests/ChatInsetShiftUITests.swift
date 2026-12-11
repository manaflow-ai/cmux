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
/// Run: `cmux-next-ios-sim.sh test ui=ChatInsetShiftUITests/testTabBack` (one scenario a test, `rounds` launches of each arm).
final class ChatInsetShiftUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }


    private var tracePath: String?
    private var scenario = "-"
    private var lines: [String] = []

    enum Position: String, CaseIterable { case bottom, mid }

    // MARK: Scenarios

    /// B2: the keyboard shows, hides on a tap and under a dragging finger, at the newest row and a few
    /// screens up. The chat stands (no stream): every move is the keyboard's or the composer's.
    @MainActor func testKbd() { each("kbd") { arm in self.keyboard(arm, name: "kbd", stream: false) } }
    /// The same while a turn streams.
    @MainActor func testKbdStream() { each("kbdstream") { arm in self.keyboard(arm, name: "kbdstream", stream: true) } }
    /// Two lines typed and sent: the composer clears and shrinks, the sent row goes in, the answer starts.
    @MainActor func testSend() { each("send") { arm in self.send(arm) } }
    /// B1: the composer's own height (lines, the slash list, an attachment), the chat standing.
    @MainActor func testCompose() { each("compose") { arm in self.compose(arm) } }
    @MainActor func testTabBack() {
        each("tabback") { arm in self.away(arm, name: "tabback") { app in self.tabAway(app) } }
    }
    /// The grid's zoom alone: the chat stands (no stream), so every move is the zoom's.
    @MainActor func testGridBack() {
        each("gridback") { arm in self.away(arm, name: "gridback", stream: false) { app in self.gridAway(app) } }
    }
    @MainActor func testBackgroundBack() {
        each("bgback") { arm in self.away(arm, name: "bgback") { app in self.backgroundAway(app) } }
    }
    @MainActor func testShortHead() { each("shorthead") { arm in self.shortChat(arm) } }
    /// The proof that these passes can see a shift: one launch with the app's DEBUG plant
    /// (`CMUX_MOBILE_CHAT_SHIFT_PLANT`: the transcript moves 60 pt in one frame, once a second).
    @MainActor func testPlant() {
        round = 1
        let arm = Arm(name: "plant", switches: [:], plant: "60")
        scenario = "plant plant r1"
        let app = launch(history: 60, stream: false, arm: arm)
        defer { finish(app) }
        guard openChat(app) else { return }
        for position in Position.allCases {
            place(app, position)
            step(app, position, "at rest 4 s") { self.pause(4) }
            step(app, position, "keyboard up") { self.raiseKeyboard(app) }
            step(app, position, "keyboard up, at rest 4 s") { self.pause(4) }
            step(app, position, "keyboard down (tap)") { self.lowerKeyboard(app, position) }
        }
    }

    /// One launch of each scenario's driver with the trial on: shows that each step is reached
    /// (Send found, the other tab and the grid's card found, the image pasted) before the counted rounds.
    @MainActor func testSmoke() {
        round = 0
        away(Arm(name: "on", switches: Self.trial), name: "tabback") { app in self.tabAway(app) }
        let both = Arm(name: "both", switches: Self.trial.merging(Self.ride.merging(Self.rest) { _, new in new }) { _, new in new })
        send(both)
        compose(both)
    }

    struct Arm {
        var name: String
        var switches: [String: String]
        var plant: String?
    }

    /// Fresh launches of each arm a scenario makes in one test, the arms in turn.
    static let rounds = 4
    /// The trial's fixes (`ZeroTrial.fixes` at f9be3b364798, 19 pairs), each as its own launch argument: the
    /// argument domain holds for the whole launch, so the fixes read once a launch get it too.
    static let trial: [String: String] = [
        "tabs.stillsOnOpen": "settled", "chat.cellFit": "cell", "chat.roomEdge": "glide", "chat.streamTail": "ahead",
        "chat.streamEnd": "ahead", "tabs.stillsAtRest": "hold", "workspaces.pageReads": "listed", "workspaces.scopeRead": "once",
        "resources.diskRead": "away", "chat.openLand": "resting", "chat.nativeKinds": "sized", "chat.editedCard": "reserved",
        "chat.openArrival": "rise", "chat.openEmpty": "known", "chat.discloseRows": "spring", "chat.relayoutHold": "reader",
        "chat.readerClamp": "live", "tabs.pageInsets": "placed", "shell.tabBarApply": "frame",
    ]
    /// The default of every switch an arm sets (the 19, this lane's two, lane S1's `chat.foregroundLand`). A launch
    /// passes each of them, at its default unless the arm sets it: the app keeps a launch argument's switch in its own
    /// defaults, so an arm that named none (the first three counted runs' `off`) ran with the arm before it still on.
    static let defaults: [String: String] = [
        "tabs.stillsOnOpen": "now", "chat.cellFit": "content", "chat.roomEdge": "snap", "chat.streamTail": "now",
        "chat.streamEnd": "now", "tabs.stillsAtRest": "redraw", "workspaces.pageReads": "store", "workspaces.scopeRead": "each",
        "resources.diskRead": "now", "chat.openLand": "apart", "chat.nativeKinds": "today", "chat.editedCard": "late",
        "chat.openArrival": "land", "chat.openEmpty": "rest", "chat.discloseRows": "cut", "chat.relayoutHold": "none",
        "chat.readerClamp": "heard", "tabs.pageInsets": "follow", "shell.tabBarApply": "turn",
        "chat.composerRide": "spring", "chat.restMeasure": "timed", "chat.foregroundLand": "chase",
    ]
    /// A scenario's own fixes, each an arm run on the trial's fixes; one without an entry runs the trial's two arms only.
    static let ride = ["chat.composerRide": "together"]
    static let rest = ["chat.restMeasure": "afterFrames"]
    static let fix: [String: [(name: String, switches: [String: String])]] = [
        "bgback": [("atOnce", ["chat.foregroundLand": "atOnce"])],
        "kbd": [("rest", rest)],
        "send": [("ride", ride), ("both", ride.merging(rest) { _, new in new })],
        "compose": [("ride", ride)],
    ]

    private var round = 1

    /// `off`: today's code. `on`: every trial fix (the control of the scenario's own fixes). Then each own fix, on those.
    @MainActor
    private func each(_ name: String, _ run: (Arm) -> Void) {
        var arms = [Arm(name: "off", switches: [:]), Arm(name: "on", switches: Self.trial)]
        for fix in Self.fix[name] ?? [] { arms.append(Arm(name: fix.name, switches: Self.trial.merging(fix.switches) { _, new in new })) }
        for round in 1...Self.rounds {
            self.round = round
            for arm in arms { run(arm) }
        }
    }

    @MainActor
    private func keyboard(_ arm: Arm, name: String, stream: Bool) {
        scenario = "\(name) \(arm.name) r\(round)"
        let app = launch(history: 60, stream: stream, arm: arm)
        defer { finish(app) }
        guard openChat(app) else { return }
        for position in Position.allCases {
            place(app, position)
            step(app, position, "keyboard up") { self.raiseKeyboard(app) }
            if stream { step(app, position, "keyboard up, 3 s of the stream") { self.pause(3) } }
            step(app, position, "keyboard down (tap)") { self.lowerKeyboard(app, position) }
            step(app, position, "keyboard up again") { self.raiseKeyboard(app) }
            step(app, position, "keyboard down (drag)") { self.dismissInteractively(app) }
            step(app, position, "at rest 2 s") { self.pause(2) }
        }
    }

    @MainActor
    private func send(_ arm: Arm) {
        scenario = "send \(arm.name) r\(round)"
        let app = launch(history: 60, stream: false, arm: arm)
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
            step(app, position, "type two lines") { field.typeText("first line\nsecond line") }
            let button = app.buttons["Send"].firstMatch
            guard button.waitForExistence(timeout: 3), button.isHittable else {
                note(position, "send: no Send button (not reached)")
                continue
            }
            step(app, position, "send") {
                button.tap()
                self.pause(1.5)
            }
            step(app, position, "the answer, 6 s") { self.pause(6) }
            if read(app).keyboardUp { step(app, position, "keyboard down (tap)") { self.lowerKeyboard(app, position) } }
        }
    }

    @MainActor
    private func compose(_ arm: Arm) {
        scenario = "compose \(arm.name) r\(round)"
        let app = launch(history: 60, stream: false, arm: arm)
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
            step(app, position, "shrink to 1 line") {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "line 1\nline 2\nline 3".count))
            }
            step(app, position, "slash list") { field.typeText("/") }
            step(app, position, "slash list gone") { field.typeText(XCUIKeyboardKey.delete.rawValue) }
            // A copied image pasted with the keyboard's own Paste (Command-V), else the edit menu's.
            step(app, position, "attachment chip") {
                UIPasteboard.general.image = Self.sampleImage()
                let thumb = app.descendants(matching: .any)["attachment.thumb"].firstMatch
                field.typeKey("v", modifierFlags: .command)
                let allow = app.buttons["Allow Paste"].firstMatch
                if allow.waitForExistence(timeout: 1.5) { allow.tap() }
                if !thumb.waitForExistence(timeout: 3) {
                    let paste = app.menuItems["Paste"].firstMatch
                    field.tap()
                    if !paste.waitForExistence(timeout: 3) { field.press(forDuration: 1.0) }
                    if paste.waitForExistence(timeout: 3) {
                        paste.tap()
                        if allow.waitForExistence(timeout: 1.5) { allow.tap() }
                    }
                }
                if !thumb.waitForExistence(timeout: 5) { self.note(position, "attachment chip: no attachment.thumb (not reached)") }
            }
            // The strip goes again, so the next position starts on a bare draft.
            let remove = app.buttons["Remove attachment"].firstMatch
            if remove.exists, remove.isHittable {
                step(app, position, "attachment removed") {
                    remove.tap()
                    self.pause(1)
                }
            }
            step(app, position, "keyboard down (tap)") { self.lowerKeyboard(app, position) }
        }
    }

    @MainActor
    private func away(_ arm: Arm, name: String, stream: Bool = true, _ leaveAndReturn: @escaping (XCUIApplication) -> Void) {
        scenario = "\(name) \(arm.name) r\(round)"
        let app = launch(history: 60, stream: stream, arm: arm)
        defer { finish(app) }
        guard openChat(app) else { return }
        for position in Position.allCases {
            place(app, position)
            step(app, position, "away 6 s and back") {
                leaveAndReturn(app)
                _ = app.buttons["agentChat.composer.collapsed"].firstMatch.waitForExistence(timeout: 10)
                self.pause(3.2)
            }
            // The same with the keyboard up when leaving.
            if raiseKeyboard(app) {
                step(app, position, "keyboard up, away 6 s and back") {
                    leaveAndReturn(app)
                    self.pause(3.2)
                }
                lowerKeyboard(app, position)
            }
        }
    }

    @MainActor
    private func shortChat(_ arm: Arm) {
        scenario = "shorthead \(arm.name) r\(round)"
        let app = launch(history: 1, stream: false, arm: arm)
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
        step(app, .bottom, "keyboard down (tap)") { self.lowerKeyboard(app, .bottom) }
        step(app, .bottom, "grid 3 s and back") {
            self.gridAway(app, seconds: 3)
            self.pause(3.2)
        }
        step(app, .bottom, "tab away 3 s and back") {
            self.tabAway(app, seconds: 3)
            self.pause(3.2)
        }
    }

    // MARK: Leaving and coming back

    @MainActor
    private func tabAway(_ app: XCUIApplication, seconds: TimeInterval = 6) {
        // A sideways fling on the page (`tabs.contentPaging`), as a thumb turns it: the chat is the first
        // tab, so the next is to the left. Not through the grid: a streaming chat's card there keeps the
        // app from idling and each tap waits its timeout out (one step took six minutes).
        // The chat's chip says which page shows, when the strip marks the selected one.
        func onChat() -> Bool {
            guard let chat = chatTab else { return false }
            let chip = app.buttons[chat.id].firstMatch
            return chip.exists && chip.isSelected
        }
        let checks = onChat()
        fling(app, left: true)
        if checks, onChat() {
            note(.bottom, "tab away: the first fling did not turn the page, flung again")
            fling(app, left: true)
        }
        pause(seconds)
        fling(app, left: false)
        var again = 0
        while checks, !onChat(), again < 2 {
            again += 1
            pause(0.6)
            fling(app, left: false)
        }
        if again > 0 { note(.bottom, "tab back: \(again) more fling(s) to turn back" + (onChat() ? "" : " (still not on the chat: not reached)")) }
        if tabRoute != "fling" {
            tabRoute = "fling"
            note(.bottom, "tab away and back by a fling on the page" + (checks ? "" : " (the strip does not mark the chat's chip: the trace's tid says whether it turned)"))
        }
    }

    /// `ContentPagingUITests.fling`: fast and just past half the page, so it turns on speed and distance alike.
    @MainActor
    private func fling(_ app: XCUIApplication, left: Bool) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let frame = app.windows.firstMatch.frame
        let y = frame.height * 0.3
        origin.withOffset(CGVector(dx: frame.width * (left ? 0.82 : 0.18), dy: y))
            .press(forDuration: 0.03, thenDragTo: origin.withOffset(CGVector(dx: frame.width * (left ? 0.28 : 0.72), dy: y)),
                   withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0)
    }

    @MainActor
    private func gridAway(_ app: XCUIApplication, seconds: TimeInterval = 6) {
        guard let chat = chatTab else {
            note(.bottom, "grid: the chat's tab is not known (not reached)")
            return
        }
        if !throughGrid(app, to: chat, wait: seconds) { note(.bottom, "grid: no Tabs button or no card (not reached)") }
    }

    /// Opens the tab grid, waits, and picks `tab`'s card (by its title, else by its place).
    @MainActor
    private func throughGrid(_ app: XCUIApplication, to tab: Tab, wait seconds: TimeInterval = 1) -> Bool {
        let button = app.buttons["Tabs"].firstMatch
        guard button.waitForExistence(timeout: 5), button.isHittable else { return false }
        button.tap()
        pause(seconds)
        let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
        var card: XCUIElement?
        if cards.firstMatch.waitForExistence(timeout: 8) {
            let all = cards.allElementsBoundByIndex
            card = all.first { !tab.label.isEmpty && $0.label.hasPrefix(tab.label) } ?? (all.count > tab.index ? all[tab.index] : all.first)
        }
        guard let card, card.isHittable else {
            let done = app.buttons["tabs.overview.done"].firstMatch
            if done.exists { done.tap() }
            return false
        }
        card.tap()
        return true
    }

    private struct Tab {
        var id: String
        var label: String
        var index: Int
    }

    private var chatTab: Tab?
    private var otherTab: Tab?
    private var tabRoute: String?

    /// The chat's tab (the selected chip) and another one of its workspace.
    @MainActor
    private func readTabs(_ app: XCUIApplication) {
        let chips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
        chatTab = nil
        otherTab = nil
        tabRoute = nil
        guard !chips.isEmpty else { return }
        let selected = chips.firstIndex { $0.isSelected } ?? 0
        func tab(_ index: Int) -> Tab { Tab(id: chips[index].identifier, label: chips[index].label, index: index) }
        chatTab = tab(selected)
        otherTab = chips.indices.first { $0 != selected }.map(tab)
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
    private func launch(history: Int, stream: Bool, arm: Arm) -> XCUIApplication {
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
        if let plant = arm.plant { app.launchEnvironment["CMUX_MOBILE_CHAT_SHIFT_PLANT"] = plant }
        // Motion as on a phone, whatever the simulator's own setting (the probe's `rm=` says what it is).
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_MOTION"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_FOLLOW_MOTION"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", "dark", "-cmux-mobile-kbd-pin-trace",
                                "-devswitch.stress.mockAgents", "on"]
        // Every switch is named in every launch: the app stores a launch argument's switch in its own defaults
        // (`DevSwitches.storeLaunchArguments`), so one an earlier arm set would stay on in the arms after it.
        var switches = Self.defaults
        for (name, value) in arm.switches { switches[name] = value }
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
        readTabs(app)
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
    private func lowerKeyboard(_ app: XCUIApplication, _ position: Position = .bottom) {
        app.coordinate(withNormalizedOffset: CGVector(dx: Self.margin, dy: 0.3)).tap()
        pause(1.5)
        if read(app).keyboardUp {
            note(position, "keyboard down (tap): the tap left it up, dragged down instead")
            dismissInteractively(app)
        }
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
        parts.append(String(format: "snaps %.0f fit %.0f planted %.0f rm %@", d("fss"), d("fit"), d("plant"), b.text("rm") ?? "-"))
        parts.append(String(format: "t %.1f-%.1f", a.value("t") ?? 0, b.value("t") ?? 0))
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
        XCTAssertFalse(lines.isEmpty, "\(scenario): no step was measured")
        attachTrace()
        lines = []
        tracePath = nil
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

    /// Each launch's trace in short: the event lines, and of each frame only what the pin analysis
    /// reads (`~/.cmux/chat-zero/shifts2/pin.py`): megabytes become a few hundred kilobytes.
    private func attachTrace() {
        guard let tracePath, let trace = try? String(contentsOfFile: tracePath, encoding: .utf8) else { return }
        let keep: Set<Substring> = ["t", "kb", "rm", "fy", "ct", "ca", "ptrk", "ri", "ry", "moff", "doff", "cs", "ib", "still", "fm", "rr", "gc", "pgs", "tid"]
        var out: [Substring] = []
        for line in trace.split(separator: "\n") {
            if line.contains(" ev=") || line.contains(" demo=") {
                out.append(line.prefix(260))
                continue
            }
            let pairs = line.split(separator: " ").filter { pair in
                guard let cut = pair.firstIndex(of: "=") else { return false }
                return keep.contains(pair[..<cut])
            }
            out.append(Substring(pairs.joined(separator: " ")))
        }
        let attachment = XCTAttachment(string: out.joined(separator: "\n"))
        attachment.name = "inset-shift-frames-\(scenario.replacingOccurrences(of: " ", with: "-")).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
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
