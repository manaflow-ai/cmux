import XCTest

/// The in-action states report's Chief lane (cmuxterm-hq `reports/ios-states/lane-chief.json`): Home's
/// Chief list, the Chief conversation and its settings, Chief Calls and voice, the Feed and the Cloud
/// screens, each reached from a normal mock launch with real taps while a mock-layer fault
/// (`CMUX_MOBILE_FAULTS`, see `MockFaults` in each module) makes the real path load, fail or hang.
/// Ids the simulator cannot show are listed in the lane's result.json with why, not here.
final class InActionChiefCaptureUITests: InActionCaptureCase {
    static let home = ["-cmux-mobile-tab", "home"]
    static let feed = ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on"]

    // MARK: Reach helpers

    @MainActor static func openChief(_ app: XCUIApplication) -> String? {
        C.tap(C.any(app, "home.chief.mac"), "Mac Chief row", timeout: 20)
    }

    @MainActor static func openChiefSettings(_ app: XCUIApplication) -> String? {
        C.steps([
            { openChief(app) },
            { C.tap(C.any(app, "conversation.header.name"), "Chief name in the header") },
        ])
    }

    @MainActor static func type(_ app: XCUIApplication, _ text: String) -> String? {
        if let miss = C.showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer") { return miss }
        app.typeText(text)
        return nil
    }

    @MainActor static func send(_ app: XCUIApplication, _ text: String) -> String? {
        C.steps([
            { openChief(app) },
            { type(app, text) },
            { C.tap(app.buttons["conversation.composer.send"].firstMatch, "Send") },
        ])
    }

    /// A slow pull down from the top of the list: the refresh wheel shows while the read runs.
    @MainActor static func pull(_ app: XCUIApplication, from: CGFloat = 0.3) -> String? {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        return nil
    }

    @MainActor static func allowMicrophoneIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: 4) { allow.tap() }
    }

    /// Dismisses iOS's notifications ask when it covers the screen (the first signed-in launch asks).
    @MainActor static func dismissNotificationsAsk(timeout: Double = 3) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deny = springboard.alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Don")).firstMatch
        if deny.waitForExistence(timeout: timeout) { deny.tap() }
    }

    /// Scrolls the Feed until `row` and its `button` are on screen, then taps the button.
    @MainActor static func feedRowButton(_ app: XCUIApplication, _ row: String, _ button: String) -> String? {
        let list = app.tables["feed.list"]
        if let miss = C.wait(list, "Feed list") { return miss }
        let target = list.cells["feed.row.\(row)"].buttons[button].firstMatch
        for _ in 0..<8 {
            if target.exists, target.isHittable { break }
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)))
            C.pause(0.4)
        }
        // Let the scroll settle, then a hittable tap on the button itself.
        C.pause(1.2)
        guard target.waitForExistence(timeout: 5), target.isHittable else { return "no hittable \(button) on \(row)" }
        target.tap()
        return nil
    }

    /// The permission row's swipe Allow, as a person allows from the Feed (FeedSwipeActionsUITests' reveal).
    @MainActor static func swipeAllow(_ app: XCUIApplication) -> String? {
        let list = app.tables["feed.list"]
        if let miss = C.wait(list, "Feed list", timeout: 30) { return miss }
        let row = list.cells["feed.row.f-permission"]
        if let miss = C.wait(row, "permission row", timeout: 10) { return miss }
        for _ in 0..<12 {
            let top = list.frame.minY + 100, limit = list.frame.minY + list.frame.height * 0.6
            if row.exists, row.frame.minY >= top, row.frame.minY <= limit { break }
            if row.exists, row.frame.minY < top { list.swipeDown(velocity: .slow) } else { list.swipeUp(velocity: .slow) }
        }
        row.swipeLeft()
        return C.tap(list.buttons["Allow"].firstMatch, "Allow action", timeout: 5)
    }

    /// A menu row by its label (UIKit menus do not carry SwiftUI identifiers).
    @MainActor static func menuRow(_ app: XCUIApplication, _ label: String) -> String? {
        C.tap(app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch, label, timeout: 8)
    }

    @MainActor static func reply(_ app: XCUIApplication, on row: String) -> String? {
        let cell = app.tables["feed.list"].cells["feed.row.\(row)"]
        return C.steps([
            { C.tap(cell.buttons["Reply"].firstMatch, "Reply on \(row)", timeout: 20) },
            { C.wait(cell.textViews.firstMatch, "reply field on \(row)", timeout: 8) },
            { cell.textViews.firstMatch.typeText("Ship it once the tests pass."); return nil },
            { C.tap(cell.buttons["Send reply"].firstMatch, "Send reply on \(row)") },
        ])
    }

    // MARK: Home (Chief list)

    @MainActor func testHomeA() {
        run([
            Scene(id: "home-loading-note", args: Self.home, expect: "Loading conversations", timeout: 9),
            Scene(id: "home-connecting-note", args: Self.home, faults: "home.list=hang", expect: "Connecting to", timeout: 9),
            Scene(id: "home-stalled", args: Self.home, faults: "home.list=hang", expect: "Couldn't load conversations", timeout: 25),
            Scene(id: "home-empty-unreachable", args: Self.home, faults: "home.kept=0,home.link=unreachable", expect: "Can't connect to"),
            Scene(id: "home-empty-offline", args: Self.home, faults: "home.kept=0,home.link=offline", expect: "is offline"),
            Scene(id: "home-empty-failed", args: Self.home, faults: "home.list=fail", expect: "Couldn't load conversations"),
            Scene(id: "home-empty-list", args: Self.home, faults: "home.kept=0,home.link=connected", expect: "No Conversations"),
            Scene(id: "home-toast-reconnecting", args: Self.home, faults: "home.kept=8,home.list=fail,home.reload=hang",
                  expect: "Reconnecting", timeout: 12),
        ])
    }

    @MainActor func testHomeB() {
        run([
            Scene(id: "home-toast-offline", args: Self.home, faults: "home.kept=8,home.link=offline:sleep", expect: "Asleep", timeout: 12),
            Scene(id: "home-toast-unreachable", args: Self.home, faults: "home.kept=8,home.link=unreachable", expect: "Offline", timeout: 12),
            Scene(id: "home-toast-refresh-failed", args: Self.home, faults: "home.kept=8,home.list=fail", expect: "Couldn't refresh", timeout: 12),
            Scene(id: "home-toast-updating", args: Self.home, faults: "home.kept=8,home.updating=on,home.link=connected",
                  expectID: "home.updating", timeout: 20),
            Scene(id: "home-pull-to-refresh", args: Self.home, env: ["CMUX_MOBILE_LIST_REFRESH_SECONDS": "60"],
                  faults: "home.kept=8,home.link=connected",
                  reach: { app in
                      C.steps([{ C.wait(C.any(app, "home.row.stress-5"), "Home rows") }, { Self.pull(app, from: 0.32) }])
                  }, hold: 0.6),
            Scene(id: "home-conversation-loading", args: Self.home, faults: "home.kept=8,home.link=connected,home.open=hang",
                  reach: { app in C.tap(C.any(app, "home.row.stress-5"), "Home row stress-5") },
                  expectID: "home.conversation.loading", hold: 0.8),
            Scene(id: "chief-home-typing", args: Self.home, faults: "home.kept=8,home.link=connected",
                  expectID: "home.pin.stress-0", hold: 1.5),
        ])
    }

    // MARK: Chief conversation

    @MainActor func testChiefA() {
        run([
            Scene(id: "chief-initial-loading", args: Self.home, faults: "chief.history=hang",
                  reach: { Self.openChief($0) }, expectID: "conversation.initialLoading", hold: 0.8),
            Scene(id: "chief-not-sent-alert", args: Self.home, faults: "chief.connect=hang,chief.reconnect=on",
                  reach: { Self.send($0, "Is the nightly green?") }, expect: "Not sent"),
            Scene(id: "chief-failure-bar", args: Self.home, faults: "chief.reply=unreachable",
                  reach: { Self.send($0, "Is the nightly green?") }, expectID: "chief.failure.bar", hold: 0.8),
            Scene(id: "chief-failure-bubble", args: Self.home, faults: "chief.reply=busy",
                  reach: { Self.send($0, "Is the nightly green?") }, expect: "model is busy", hold: 0.8),
            Scene(id: "chief-outbox-waiting", args: Self.home + ["-cmux-mobile-chief-link-drop", "lost", "-cmux-mobile-chief-link-back", "40"],
                  faults: "chief.mac=on",
                  reach: { Self.send($0, "Is the nightly green?") }, expect: "Waiting for", timeout: 15),
            Scene(id: "chief-typing", args: Self.home + ["-cmux-mobile-chief-live"],
                  reach: { Self.openChief($0) }, expect: "Checking the sample project", hold: 1.0),
            Scene(id: "chief-live-detail-running", args: Self.home + ["-cmux-mobile-chief-live"], faults: "chief.live=running",
                  reach: { app in
                      C.steps([{ Self.openChief(app) },
                               { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Checking the sample project")).firstMatch,
                                       "live status line") }])
                  }, expect: "swift test --package-path sample", hold: 1.0),
        ])
    }

    @MainActor func testChiefB() {
        run([
            Scene(id: "chief-slash-loading", args: Self.home, faults: "chief.engine=hang,chief.slash=mac",
                  reach: { app in C.steps([{ Self.openChief(app) }, { Self.type(app, "/") }]) }, expect: "Loading skills"),
            Scene(id: "chief-slash-failed", args: Self.home, faults: "chief.engine=busy,chief.slash=mac",
                  reach: { app in
                      C.steps([{ Self.openChief(app) }, { Self.type(app, "/") }, { C.pause(1.5); app.typeText("t"); return nil }])
                  }, expect: "Couldn't load skills"),
            Scene(id: "chief-slash-empty", args: Self.home, faults: "chief.slash=empty",
                  reach: { app in C.steps([{ Self.openChief(app) }, { Self.type(app, "/") }]) }, expect: "no skills yet"),
            Scene(id: "chief-settings-status", args: Self.home, reach: { Self.openChiefSettings($0) }, expect: "Not connected to your Mac"),
            Scene(id: "chief-settings-no-control", args: Self.home, reach: { Self.openChiefSettings($0) }, expect: "to choose Chief"),
            Scene(id: "chief-settings-asking", args: Self.home, faults: "chief.engine=hang",
                  reach: { Self.openChiefSettings($0) }, expect: "Asking Chief on the Mac"),
            Scene(id: "chief-settings-problem", args: Self.home, faults: "chief.engine=busy",
                  reach: { Self.openChiefSettings($0) }, expectID: "chief.settings.problem", hold: 0.8),
            Scene(id: "chief-settings-action-failed", args: Self.home, faults: "chief.engine=ok,chief.engineSet=fail",
                  reach: { app in
                      C.steps([
                          { Self.openChiefSettings(app) },
                          { C.tap(app.buttons["chief.settings.model"].firstMatch, "Model picker") },
                          { C.tap(app.buttons["Sonnet"].firstMatch, "Sonnet") },
                      ])
                  }, expect: "Couldn't save the change"),
        ])
    }

    // MARK: Chief Calls and voice

    @MainActor func testVoice() {
        let callArgs = Self.home + ["-devswitch.features.chiefCalls", "on"]
        let voiceArgs = ["-cmux-mobile-demo", "voice-chat", "-devswitch.features.voice", "on"]
        let voiceEnv = ["CMUX_MOBILE_VOICE_MODE_DEMO": "1", "CMUX_MOBILE_VOICE_MODE_DEMO_PROMPT": "what changed today"]
        let keyArgs = ["-cmux-mobile-settings-page", "chiefCalls", "-devswitch.features.chiefCalls", "on"]
        let addKey: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([
                { C.tap(app.descendants(matching: .any)["settings.chiefCalls.keyField"].firstMatch, "API key field", timeout: 20) },
                { app.typeText("sk-proj-mock0000000000000000000000"); return nil },
                { C.tap(app.buttons["settings.chiefCalls.save"].firstMatch, "Save key") },
            ])
        }
        let call: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([
                { Self.openChiefSettings(app) },
                { C.tap(app.buttons["chief.settings.call"].firstMatch, "Call Chief") },
                { Self.allowMicrophoneIfAsked(); return nil },
            ])
        }
        run([
            Scene(id: "chief-calls-key-checking", args: keyArgs, faults: "openai.key=none,openai.keyCheck=hang",
                  reach: addKey, expect: "Checking with OpenAI"),
            Scene(id: "chief-calls-key-errors", args: keyArgs, faults: "openai.key=none,openai.keyCheck=401",
                  reach: addKey, expect: "OpenAI refused this key"),
            Scene(id: "voice-mode-connecting", args: voiceArgs, env: voiceEnv, faults: "voice.connect=hang",
                  reach: { C.tap($0.buttons["agentChat.composer.voice"].firstMatch, "voice button", timeout: 25) },
                  expect: "Connecting"),
            Scene(id: "voice-mode-failed", args: voiceArgs, env: voiceEnv, faults: "voice.connect=fail",
                  reach: { C.tap($0.buttons["agentChat.composer.voice"].firstMatch, "voice button", timeout: 25) },
                  expect: "Couldn", hold: 0.8),
            Scene(id: "call-connecting", args: callArgs, env: ["CMUX_MOBILE_CALL_DEMO": "hold"],
                  faults: "openai.key=none,call.connect=hang", reach: call, expect: "Connecting"),
            Scene(id: "call-failed", args: callArgs, env: ["CMUX_MOBILE_CALL_DEMO": "hold"],
                  faults: "openai.key=none,call.connect=fail", reach: call, expect: "Call failed"),
        ])
    }

    @MainActor func testVoiceNote() {
        let args = ["-cmux-mobile-run-intent", "voice-note", "-devswitch.features.voice", "on"]
        let base = "chief.account=on,voicenote.outbox=clear,voicenote.mic=grant,voicenote.record=fake"
        let end: @MainActor (XCUIApplication) -> String? = { app in
            Self.dismissNotificationsAsk()
            return C.tap(C.any(app, "chief-call-end"), "End", timeout: 25)
        }
        let settle: @MainActor (XCUIApplication) -> String? = { _ in Self.dismissNotificationsAsk(timeout: 6); return nil }
        run([
            Scene(id: "voice-note-states", args: args, faults: "chief.account=on,voicenote.outbox=clear,voicenote.mic=hang", reach: settle,
                  expect: "Waiting for microphone access", timeout: 25),
            Scene(id: "voice-note-states+saving", args: args, faults: base + ",voicenote.stop=hang", reach: end, expect: "Saving"),
            Scene(id: "voice-note-states+transcribing", args: args, faults: base + ",voicenote.transcribe=hang", reach: end,
                  expect: "Transcribing"),
            Scene(id: "voice-note-states+sending", args: args, faults: base + ",voicenote.transcribe=text,voicenote.deliver=hang",
                  reach: end, expect: "Sending to Chief"),
            Scene(id: "voice-note-states+saved", args: args, faults: base + ",voicenote.transcribe=text,voicenote.deliver=fail",
                  reach: end, expect: "It sends when your Chief"),
            Scene(id: "voice-note-failed", args: args, faults: "chief.account=on,voicenote.outbox=clear,voicenote.mic=grant,voicenote.record=fail",
                  reach: settle, expect: "Recording couldn", timeout: 25),
            Scene(id: "voice-note-failed+microphone", args: args, faults: "chief.account=on,voicenote.outbox=clear,voicenote.mic=deny", reach: settle,
                  expect: "use the microphone", timeout: 25),
        ])
    }

    // MARK: Feed

    @MainActor func testFeedA() {
        run([
            Scene(id: "feed-connecting", args: Self.feed, faults: "feed.load=hang", expect: "Connecting to your Mac"),
            Scene(id: "feed-empty", args: Self.feed, faults: "feed.load=empty", expect: "No events"),
            Scene(id: "feed-filtered-empty", args: Self.feed, faults: "feed.load=empty",
                  reach: { C.tap($0.buttons["Errors"].firstMatch, "Errors filter") }, expect: "No matching events"),
            Scene(id: "feed-refresh-error", args: Self.feed, faults: "feed.refresh=fail",
                  reach: { app in C.steps([{ C.wait(app.tables["feed.list"], "Feed list") }, { Self.pull(app) }]) },
                  expect: "Not connected to your Mac"),
            Scene(id: "feed-pull-to-refresh", args: Self.feed, faults: "feed.refresh=hang",
                  reach: { app in C.steps([{ C.wait(app.tables["feed.list"], "Feed list") }, { Self.pull(app) }]) }, hold: 0.6),
            Scene(id: "feed-row-failed-chip", args: Self.feed,
                  reach: { C.tap($0.buttons["Errors"].firstMatch, "Errors filter") }, expectID: "feed.row.f-failed", hold: 0.6),
        ])
    }

    @MainActor func testFeedB() {
        run([
            Scene(id: "feed-permission-sending", args: Self.feed, faults: "feed.respond=hang",
                  reach: { Self.swipeAllow($0) }, hold: 1.0),
            Scene(id: "feed-row-error", args: Self.feed, faults: "feed.respond=fail",
                  reach: { Self.swipeAllow($0) }, hold: 1.5),
            Scene(id: "feed-reply-sending", args: Self.feed + ["-cmux-mobile-feed-marks"], faults: "feed.terminalReply=hang",
                  reach: { Self.reply($0, on: "f-marks-terminal") }, hold: 1.2),
            Scene(id: "feed-reply-failed", args: Self.feed + ["-cmux-mobile-feed-marks"],
                  reach: { Self.reply($0, on: "f-marks-other") }, hold: 1.5),
            Scene(id: "feed-clear-failed", args: Self.feed, faults: "feed.clearAll=fail",
                  reach: { app in
                      C.steps([{ C.tap(app.buttons["Filter"].firstMatch, "Filter menu") },
                               { Self.menuRow(app, "Clear All Notifications") }])
                  }, expect: "clear notifications"),
            Scene(id: "feed-mark-read-failed", args: Self.feed, faults: "feed.markAllRead=fail",
                  reach: { app in
                      C.steps([{ C.tap(app.buttons["Filter"].firstMatch, "Filter menu") },
                               { Self.menuRow(app, "Mark All Notifications as Read") }])
                  }, expect: "mark notifications"),
        ])
    }

    // MARK: Cloud

    @MainActor func testCloud() {
        let cloud = "cloud.gate=on,cloud.service=mock"
        let computer: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ Self.openChiefSettings(app) }, { C.wait(C.any(app, "chief.settings.status"), "Chief info") },
                     { C.scrollDown(app) }])
        }
        run([
            Scene(id: "cloud-chats-connect-mac", args: Self.home, faults: "cloud.gate=on",
                  reach: { C.tap($0.buttons["Cloud chats"].firstMatch, "Cloud chats button", timeout: 20) },
                  expect: "Connect your Mac"),
            Scene(id: "home-cloud-note", args: Self.home, faults: cloud, expectID: "home.chief.cloudStatus", hold: 0.6),
            Scene(id: "home-cloud-note+not-on-server", args: Self.home, faults: cloud + ",cloud.brains=404",
                  expect: "not available on this server"),
            Scene(id: "home-chief-creating", args: Self.home, faults: cloud + ",cloud.chief.create=hang",
                  reach: { app in
                      C.steps([{ C.tap(C.any(app, "home.chief.create"), "Create Cloud Chief", timeout: 20) },
                               { C.tap(app.buttons["home.chief.newCreate"].firstMatch, "Create in New Chief") }])
                  }, expectID: "home.chief.creating", hold: 0.6),
            Scene(id: "home-cloud-change-error", args: Self.home, faults: cloud + ",cloud.chiefs=one,cloud.chief.create=fail",
                  reach: { app in
                      C.steps([{ C.longPress(C.any(app, "home.chief"), "Cloud Chief") },
                               { C.tap(app.buttons["New Chief"].firstMatch, "New Chief") },
                               { C.tap(app.buttons["home.chief.newCreate"].firstMatch, "Create in New Chief") }])
                  }, expect: "make another Chief"),
            Scene(id: "chief-computer-asleep", args: Self.home, faults: "cloud.gate=on,cloud.computer=paused",
                  reach: computer, expect: "Computer is asleep"),
            Scene(id: "chief-computer-waking", args: Self.home, faults: "cloud.gate=on,cloud.computer=starting",
                  reach: computer, expect: "Waking up"),
            Scene(id: "chief-computer-unavailable", args: Self.home, faults: "cloud.gate=on,cloud.computer=running",
                  reach: computer, expect: "Computer isn"),
        ])
    }
}
