import XCTest

/// What the phone says when its Mac refuses this iPhone's agent chat (T45), from the Mac's own
/// bytes read by the live code (DemoDriver+MacRefusals.swift, DemoMacRefusals.swift):
/// - a chat's first message, whose start (`agent-session-start`) the Mac refuses:
///   - `daemon.updating` (its cmux finishing an update) and `acpmux.outdated` (its agent service
///     not updated yet): asked again quietly, then "cmux on <Mac> is finishing an update; try
///     again in a moment.";
///   - `device.revoked` (the person removed this iPhone on the Mac): "This iPhone was removed from <Mac>…";
///   - `daemon.outdated` (an older Mac): "Update cmux on <Mac>…";
///   - `device.pending` (the Mac still setting up this iPhone's access): asked again quietly, then
///     "<Mac> is still setting up this iPhone's access; try again in a moment.";
///   - `chief.separate_agent_service` (Chief there on a separate agent service): "Chief on <Mac>
///     runs on a separate agent service, so it takes this iPhone's chats only while Full access is
///     on."; `chief.owner_outdated` (an older cmux runs Chief there): "An older cmux runs Chief on
///     <Mac>, so it takes this iPhone's chats only while Full access is on."; `chief.access_unconfirmed`
///     (cmux there could not confirm this iPhone's access): "cmux on <Mac> couldn't confirm this
///     iPhone's access. Open cmux on the Mac, then try again.";
/// - a message in a running chat on a Mac that names its reasons, which it refuses:
///   - `device.revoked`: "This iPhone was removed from <Mac>…", the draft back;
///   - `chief.separate_agent_service`, `chief.owner_outdated`, `chief.access_unconfirmed`: the same
///     sentences as the start's, the draft back;
///   - `device.replaced` (its credential replaced by the Mac app), `device.full_access_changed`
///     (Full access changed since the channel opened): the message shows as the chat's turn,
///     "Reconnecting to <Mac>…", with no error and nothing back in the composer, and goes on the
///     fresh channel.
/// Never the Mac's English, nor "The Mac didn't start the chat: …". Each test saves a frame of
/// what it checks.
final class MacRefusalCopyUITests: XCTestCase {
    static let mac = "MacBook Pro"
    static let message = "Ship it"
    static let chiefSeparate = "Chief on \(mac) runs on a separate agent service, so it takes this iPhone's chats only while Full access is on."
    static let chiefOwnerOutdated = "An older cmux runs Chief on \(mac), so it takes this iPhone's chats only while Full access is on."
    static let chiefUnconfirmed = "cmux on \(mac) couldn't confirm this iPhone's access. Open cmux on the Mac, then try again."

    override func setUp() {
        continueAfterFailure = true
    }

    // MARK: A chat's first message (the start)

    @MainActor func testStartOnAMacFinishingAnUpdateSaysTryAgainInAMoment() throws {
        try refusedStart("daemon.updating", look: "start-daemon-updating", quiet: true,
                         says: "cmux on \(Self.mac) is finishing an update; try again in a moment")
    }

    @MainActor func testStartOnAMacWhoseAgentServiceIsUpdatingSaysTryAgainInAMoment() throws {
        try refusedStart("acpmux.outdated", look: "start-acpmux-outdated", quiet: true,
                         says: "cmux on \(Self.mac) is finishing an update; try again in a moment")
    }

    @MainActor func testStartOnAMacThisIPhoneWasRemovedFromSaysSo() throws {
        try refusedStart("device.revoked", look: "start-device-revoked", quiet: false,
                         says: "This iPhone was removed from \(Self.mac)")
    }

    @MainActor func testStartOnAnOlderMacSaysUpdateCmux() throws {
        try refusedStart("daemon.outdated", look: "start-daemon-outdated", quiet: false,
                         says: "Update cmux on \(Self.mac)")
    }

    @MainActor func testStartOnAMacStillSettingUpThisIPhoneSaysSoAfterTheQuietTries() throws {
        try refusedStart("device.pending", look: "start-device-pending", quiet: true,
                         says: "\(Self.mac) is still setting up this iPhone's access; try again in a moment.")
    }

    @MainActor func testStartChiefOnASeparateAgentServiceRefusesSaysSo() throws {
        try refusedStart("chief.separate_agent_service", look: "start-chief-separate", quiet: false, says: Self.chiefSeparate)
    }

    @MainActor func testStartAnOlderCmuxRunningChiefRefusesSaysSo() throws {
        try refusedStart("chief.owner_outdated", look: "start-chief-owner-outdated", quiet: false, says: Self.chiefOwnerOutdated)
    }

    @MainActor func testStartChiefsLaneCouldNotConfirmAccessSaysToOpenCmux() throws {
        try refusedStart("chief.access_unconfirmed", look: "start-chief-unconfirmed", quiet: false, says: Self.chiefUnconfirmed)
    }

    // MARK: A message in a chat

    @MainActor func testMessageOnAMacThisIPhoneWasRemovedFromSaysSo() throws {
        try refusedMessage("device.revoked", look: "chat-device-revoked", says: "This iPhone was removed from \(Self.mac)")
    }

    @MainActor func testMessageChiefOnASeparateAgentServiceRefusesSaysSo() throws {
        try refusedMessage("chief.separate_agent_service", look: "chat-chief-separate", says: Self.chiefSeparate)
    }

    @MainActor func testMessageAnOlderCmuxRunningChiefRefusesSaysSo() throws {
        try refusedMessage("chief.owner_outdated", look: "chat-chief-owner-outdated", says: Self.chiefOwnerOutdated)
    }

    @MainActor func testMessageChiefsLaneCouldNotConfirmAccessSaysToOpenCmux() throws {
        try refusedMessage("chief.access_unconfirmed", look: "chat-chief-unconfirmed", says: Self.chiefUnconfirmed)
    }

    @MainActor func testMessageOnAReplacedCredentialWaitsReconnectingAndGoes() throws {
        try reconnects("device.replaced", look: "chat-device-replaced")
    }

    @MainActor func testMessageAfterFullAccessChangedWaitsReconnectingAndGoes() throws {
        try reconnects("device.full_access_changed", look: "chat-full-access-changed")
    }

    // MARK: Checks

    /// The tab's first message; the Mac refuses its start with `reason`. `quiet`: a refusal that
    /// passes in a moment, asked again with nothing said for the first seconds.
    @MainActor private func refusedStart(_ reason: String, look: String, quiet: Bool, says line: String) throws {
        let app = launch("agent-refused-start", reason: reason)
        defer { app.terminate() }
        send(Self.message, in: app)
        let toast = app.descendants(matching: .any)["agentChat.clientError"].firstMatch
        if quiet {
            pause(3)
            shot(app, "refusal-\(look)-1-asking")
            XCTAssertFalse(toast.exists, "\(look): asked again quietly first, nothing said\n\(toast.debugDescription)")
        }
        XCTAssertTrue(toast.waitForExistence(timeout: 40), "\(look): the refusal shows\n\(app.debugDescription)")
        pause(0.8) // the toast fades in: its frame shows it settled
        shot(app, "refusal-\(look)-2-refused")
        XCTAssertTrue(text(app, line).exists, "\(look): says \"\(line)\"\n\(toast.debugDescription)")
        assertNoMacEnglish(app, look)
        XCTAssertEqual(composerText(app), Self.message, "\(look): the draft comes back")
    }

    /// A message in the chat the Mac refuses for this iPhone with `reason`: the refusal in the
    /// phone's words, the draft back in the composer.
    @MainActor private func refusedMessage(_ reason: String, look: String, says line: String) throws {
        let app = launch("agent-refused-chat", reason: reason)
        defer { app.terminate() }
        openChat(app, look: look)
        send(Self.message, in: app)
        let toast = app.descendants(matching: .any)["agentChat.clientError"].firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 30), "\(look): the refusal shows\n\(app.debugDescription)")
        pause(0.8) // the toast fades in: its frame shows it settled
        shot(app, "refusal-\(look)-1-refused")
        XCTAssertTrue(text(app, line).exists, "\(look): says \"\(line)\"\n\(toast.debugDescription)")
        assertNoMacEnglish(app, look)
        XCTAssertEqual(composerText(app), Self.message, "\(look): the draft comes back")
    }

    /// A message the Mac refuses for its channel: shown as the chat's turn while a fresh channel
    /// comes ("Reconnecting to <Mac>…"), nothing said in a toast and nothing back in the composer;
    /// then it runs there.
    @MainActor private func reconnects(_ reason: String, look: String) throws {
        let app = launch("agent-refused-chat", reason: reason)
        defer { app.terminate() }
        openChat(app, look: look)
        send(Self.message, in: app)
        pause(1.2)
        shot(app, "refusal-\(look)-1-held")
        let toast = app.descendants(matching: .any)["agentChat.clientError"].firstMatch
        XCTAssertTrue(app.staticTexts[Self.message].exists, "\(look): the message shows in the chat\n\(app.debugDescription)")
        XCTAssertTrue(text(app, "Reconnecting to \(Self.mac)").exists, "\(look): its turn says it is reconnecting\n\(app.debugDescription)")
        XCTAssertFalse(toast.exists, "\(look): no error\n\(toast.debugDescription)")
        XCTAssertTrue(text(app, "Done on the fresh channel.").waitForExistence(timeout: 30),
                      "\(look): the message runs on the fresh channel\n\(app.debugDescription)")
        pause(0.8)
        shot(app, "refusal-\(look)-2-sent")
        XCTAssertFalse(toast.exists, "\(look): no error\n\(toast.debugDescription)")
        assertNoMacEnglish(app, look)
        XCTAssertNotEqual(composerText(app), Self.message, "\(look): nothing came back to the composer")
    }

    /// The chat with its earlier turn, before the message.
    @MainActor private func openChat(_ app: XCUIApplication, look: String) {
        XCTAssertTrue(text(app, "All 42 link tests pass.").waitForExistence(timeout: 30), "\(look): the chat\n\(app.debugDescription)")
        pause(0.8)
    }

    /// Neither the Mac's English nor the start's old wrapper of it shows.
    @MainActor private func assertNoMacEnglish(_ app: XCUIApplication, _ look: String) {
        for english in ["The Mac didn't start the chat", "on this Mac", "this phone"] {
            XCTAssertFalse(text(app, english).exists, "\(look): \"\(english)\" shows\n\(text(app, english).debugDescription)")
        }
    }

    // MARK: Launch and frames

    @MainActor private func launch(_ demo: String, reason: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_REFUSAL"] = reason
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", "light", "-cmux-mobile-demo", demo]
        app.launch()
        return app
    }

    @MainActor private func send(_ message: String, in app: XCUIApplication) {
        let collapsed = app.buttons["agentChat.composer.collapsed"]
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 20), collapsed.exists { collapsed.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer\n\(app.debugDescription)")
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
        // The chat scene starts with an empty composer (it clears the tab's draft an earlier test's
        // refusal gave back), so the message is the composer's only text.
        field.typeText(message)
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10), "the Send button\n\(app.debugDescription)")
        send.tap()
    }

    /// The composer's text, opening the composer when the chat shows it collapsed.
    @MainActor private func composerText(_ app: XCUIApplication) -> String? {
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 5) {
            let collapsed = app.buttons["agentChat.composer.collapsed"]
            if collapsed.exists { collapsed.tap() }
        }
        guard field.waitForExistence(timeout: 10) else { return nil }
        return field.value as? String
    }

    @MainActor private func text(_ app: XCUIApplication, _ fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds) // test: lets the page draw
    }
}
