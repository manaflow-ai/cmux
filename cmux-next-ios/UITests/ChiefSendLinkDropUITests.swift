import XCTest

/// Aziz, 2026-12-05, iPhone on 5G: "sometimes Chief messages I send on iOS end up not delivered, then
/// get sent a few seconds later or get sent on second attempt." The mock Chief's link drill
/// (`-cmux-mobile-chief-link-drop`, ChiefMockBackend.LinkDrill) drops the link under the first send and
/// brings it back a few seconds later, as the phone's link to the Mac does on a cellular network.
///
/// The message must say it waits ("Waiting for …"), never Not Delivered, and go out once when the
/// link is back: one bubble, acknowledged by Chief. `lost`: the message died with the link (before,
/// it stayed Not Delivered until Try Again). `landed`: Chief took it and only its answer was lost
/// (before, Not Delivered flipped to Delivered when the link came back).
///
/// The test watches the whole drop before it judges, so a failing run's recording shows the old
/// timeline (Not Delivered, then Delivered or stuck).
final class ChiefSendLinkDropUITests: XCTestCase {
    /// Seconds the drill's link stays down.
    private let linkBack = 6.0

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testALostMessageWaitsAndGoesOutOnce() throws {
        try drop("lost", text: "Did the nightly build finish?", appearance: .light)
    }

    @MainActor func testALostMessageWaitsAndGoesOnceInDarkMode() throws {
        try drop("lost", text: "Did the nightly build finish?", appearance: .dark)
    }

    @MainActor func testAMessageChiefTookIsNotPostedTwice() throws {
        try drop("landed", text: "Ship the release notes", appearance: .light)
    }

    @MainActor func testAMessageChiefTookIsNotPostedTwiceInDarkMode() throws {
        try drop("landed", text: "Ship the release notes", appearance: .dark)
    }

    /// What the conversation showed while the link was down and after it came back.
    private struct Timeline {
        var waiting: TimeInterval?
        var notDelivered: TimeInterval?
        var acknowledged: TimeInterval?
    }

    @MainActor
    private func drop(_ mode: String, text: String, appearance: XCUIDevice.Appearance) throws {
        let look = appearance == .dark ? "dark" : "light"
        let previous = XCUIDevice.shared.appearance
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = previous }

        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmux-mobile-chief-link-drop", mode,
                                "-cmux-mobile-chief-link-back", String(linkBack)]
        app.launchArguments += ZeroArm.arguments
        app.launch()

        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        field.tap()
        field.typeText(text)
        attach(app, "\(mode)-\(look)-1-typed")
        app.buttons["conversation.composer.send"].tap()
        let sentAt = Date()

        // My message's cells: `conversation.message.<id>`, `local:` until Chief has it, then Chief's id.
        let mine = Bubbles(app: app, text: text, idPrefix: "conversation.message.")
        let acknowledged = Bubbles(app: app, text: text, idPrefix: "conversation.message.msg_")
        let waiting = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Waiting for'")).firstMatch
        let notDelivered = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Not Delivered'")).firstMatch

        // Watch the drop: what shows, and when. Up to the link's return plus a reconnect's worth.
        var seen = Timeline()
        let deadline = sentAt.addingTimeInterval(linkBack + 20)
        while Date() < deadline {
            let at = Date().timeIntervalSince(sentAt)
            if seen.waiting == nil, waiting.exists {
                seen.waiting = at
                attach(app, "\(mode)-\(look)-2-waiting")
            }
            if seen.notDelivered == nil, notDelivered.exists {
                seen.notDelivered = at
                attach(app, "\(mode)-\(look)-2-not-delivered")
            }
            if seen.acknowledged == nil, acknowledged.exists {
                seen.acknowledged = at
                attach(app, "\(mode)-\(look)-3-acknowledged")
            }
            // Settled: acknowledged, and long enough after for a second copy to show up.
            if let done = seen.acknowledged, at > done + 3 { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        attach(app, "\(mode)-\(look)-4-end")
        let summary = "waiting at \(seen.waiting.map { String(format: "%.1f s", $0) } ?? "never"), "
            + "Not Delivered at \(seen.notDelivered.map { String(format: "%.1f s", $0) } ?? "never"), "
            + "acknowledged at \(seen.acknowledged.map { String(format: "%.1f s", $0) } ?? "never")"
        let note = XCTAttachment(string: summary)
        note.name = "\(mode)-\(look)-timeline"
        note.lifetime = .keepAlways
        add(note)

        XCTAssertNotNil(seen.waiting, "the message says it waits for the link (\(summary))\n\(app.debugDescription)")
        XCTAssertNil(seen.notDelivered, "never Not Delivered while the link comes back (\(summary))")
        XCTAssertNotNil(seen.acknowledged, "it went out when the link was back (\(summary))\n\(app.debugDescription)")
        XCTAssertEqual(mine.count, 1, "one bubble: Chief got it once (\(summary))\n\(app.debugDescription)")
    }

    /// Message cells with `text`: the cell's label is its bubble's, and its bubble is also its child.
    private struct Bubbles {
        let app: XCUIApplication
        let text: String
        let idPrefix: String

        @MainActor var count: Int {
            let cells = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", idPrefix))
            let byLabel = cells.matching(NSPredicate(format: "label CONTAINS %@", text)).count
            let byChild = cells.containing(NSPredicate(format: "label CONTAINS %@", text)).count
            return max(byLabel, byChild)
        }

        @MainActor var exists: Bool { count > 0 }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
