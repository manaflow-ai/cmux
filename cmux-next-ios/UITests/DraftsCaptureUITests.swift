import XCTest

/// Drafts on this iPhone while no Mac is reachable: Workspaces' offline states offer a notepad, its
/// drafts stay on the phone, and once a Mac is back "N Drafts to Send" waits beside the compose button
/// and a draft goes to the Mac as a new agent chat with the draft in its message box. Every state in
/// light and dark (`testDraftsStates`, named `uistate~~9 Drafts~~<id>~~<look>`), and the flows with
/// real taps (`test…`), which fail the run when Drafts does not do its job.
final class DraftsCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let group = "9 Drafts"
    private static let offline = ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-mock-macs-offline", "YES"]
    private static let offlineEmpty = offline + ["-cmux-mobile-mock-no-workspaces", "YES"]
    private static let online = ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-agent-chats"]
    private static let largeText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    private static func drafts(_ count: Int, waiting: Int = 0) -> [String: String] {
        ["CMUX_MOBILE_PHONE_DRAFTS": "\(count)", "CMUX_MOBILE_PHONE_DRAFTS_WAITING": "\(waiting)"]
    }

    @MainActor
    private static func type(_ app: XCUIApplication, _ text: String) -> String? {
        let field = C.any(app, "drafts.editor")
        guard field.waitForExistence(timeout: 10) else { return "no draft editor" }
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 1.5), tip.isHittable { tip.tap() }
        field.tap()
        field.typeText(text)
        return nil
    }

    @MainActor
    private static func firstRow(_ app: XCUIApplication) -> XCUIElement { C.any(app, "drafts.row").firstMatch }

    // MARK: Every state

    @MainActor
    func testDraftsStates() {
        let g = Self.group
        capture([
            // Workspaces with every Mac offline: the note, then the drafts line.
            Scene(group: g, id: "01 offline rows, no drafts", args: Self.offline,
                  reach: { Self.wait(C.any($0, "workspaces.drafts.line"), "no drafts line") }),
            Scene(group: g, id: "02 offline rows, 3 drafts", args: Self.offline, env: Self.drafts(3),
                  reach: { Self.wait(C.any($0, "workspaces.drafts.line"), "no drafts line") }),
            Scene(group: g, id: "03 offline empty page, no drafts", args: Self.offlineEmpty,
                  reach: { Self.wait(C.any($0, "workspaces.empty.asleep"), "no offline empty state") }),
            Scene(group: g, id: "04 offline empty page, 3 drafts", args: Self.offlineEmpty, env: Self.drafts(3),
                  reach: { Self.wait(C.any($0, "workspaces.empty.asleep"), "no offline empty state") }),
            Scene(group: g, id: "05 Start cmux, drafts below", args: Self.offlineEmpty + ["-cmux-mobile-mock-mac-standby", "starts"],
                  env: Self.drafts(2), reach: { Self.wait(C.any($0, "workspaces.empty.startable"), "no Start cmux state") }),
            // The notepad.
            Scene(group: g, id: "06 New Draft, empty", args: Self.offlineEmpty,
                  reach: { app in C.tap(app.buttons["Write a Draft"].firstMatch, "Write a Draft") }),
            Scene(group: g, id: "07 New Draft, typed", args: Self.offlineEmpty, reach: { app in
                C.steps([
                    { C.tap(app.buttons["Write a Draft"].firstMatch, "Write a Draft") },
                    { Self.type(app, "Add retry with backoff to the upload queue\nThree tries, doubling from 1 s.") },
                ])
            }),
            Scene(group: g, id: "08 Drafts, no Mac online", args: Self.offline + ["-cmux-mobile-open-drafts"], env: Self.drafts(4, waiting: 2),
                  reach: { app in Self.wait(Self.firstRow(app), "no draft rows") }),
            Scene(group: g, id: "09 Drafts, empty", args: Self.offline + ["-cmux-mobile-open-drafts"],
                  reach: { app in Self.wait(C.any(app, "drafts.empty"), "no empty state") }),
            Scene(group: g, id: "10 Drafts, row menu offline", args: Self.offline + ["-cmux-mobile-open-drafts"],
                  env: Self.drafts(4), reach: { app in
                      let row = Self.firstRow(app)
                      guard row.waitForExistence(timeout: 10) else { return "no draft rows" }
                      row.press(forDuration: 1.0)
                      return Self.wait(app.buttons["Copy"].firstMatch, "no row menu", timeout: 5)
                  }),
            // A Mac is back.
            Scene(group: g, id: "11 Mac back, 2 drafts to send", args: Self.online, env: Self.drafts(4, waiting: 2),
                  reach: { Self.wait(C.any($0, "workspaces.draftsToSend"), "no drafts-to-send capsule") }),
            Scene(group: g, id: "12 Mac back, compose panel Drafts row", args: Self.online, env: Self.drafts(4), reach: { app in
                C.steps([
                    { C.tap(C.any(app, "workspaces.new"), "compose button") },
                    { Self.wait(C.any(app, "workspaces.compose.drafts"), "no Drafts row") },
                ])
            }),
            Scene(group: g, id: "13 Mac back, a draft open with Start Agent Chat", args: Self.online + ["-cmux-mobile-open-drafts"],
                  env: Self.drafts(4, waiting: 2), reach: { app in
                      C.steps([
                          { C.tap(Self.firstRow(app), "first draft") },
                          { Self.wait(C.any(app, "drafts.send"), "no Start Agent Chat") },
                      ])
                  }),
            Scene(group: g, id: "14 Mac back, Start Agent Chat folders", args: Self.online + ["-cmux-mobile-open-drafts"],
                  env: Self.drafts(4), reach: { app in
                      C.steps([
                          { C.tap(Self.firstRow(app), "first draft") },
                          { C.tap(C.any(app, "drafts.send").firstMatch, "Start Agent Chat") },
                      ])
                  }),
            // Accessibility text sizes.
            Scene(group: g, id: "15 AX-L offline rows, 3 drafts", args: Self.offline + Self.largeText, env: Self.drafts(3),
                  reach: { Self.wait(C.any($0, "workspaces.drafts.line"), "no drafts line") }),
            Scene(group: g, id: "16 AX-L Drafts list", args: Self.offline + Self.largeText + ["-cmux-mobile-open-drafts"],
                  env: Self.drafts(4, waiting: 2), reach: { app in Self.wait(Self.firstRow(app), "no draft rows") }),
            Scene(group: g, id: "17 AX-L Mac back, 2 drafts to send", args: Self.online + Self.largeText, env: Self.drafts(4, waiting: 2),
                  reach: { Self.wait(C.any($0, "workspaces.draftsToSend"), "no drafts-to-send capsule") }),
        ])
    }

    // MARK: Flows

    /// Every Mac offline: a draft written from Workspaces is kept as it is typed, listed, and counted on
    /// the offline page; then the Mac starts and "1 Draft to Send" appears beside the compose button.
    @MainActor
    func testWriteOfflineThenOfferedWhenTheMacIsBack() {
        let app = launch(Self.offlineEmpty + ["-cmux-mobile-mock-mac-standby", "starts"])
        XCTAssertNil(C.tap(app.buttons["Write a Draft"].firstMatch, "Write a Draft"), "the offline page offers Write a Draft")
        XCTAssertNil(Self.type(app, "Add retry with backoff to the upload queue"))
        attachFlowShot("flow 1 typed offline")

        // Back to the list: the draft is there, waiting for a Mac.
        XCTAssertNil(C.tap(app.navigationBars.buttons.firstMatch, "Back"))
        let row = Self.firstRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Drafts lists the draft")
        XCTAssertTrue(row.label.contains("Add retry with backoff"), "got \(row.label)")
        XCTAssertTrue(row.label.contains("Waiting for a Mac"), "got \(row.label)")
        attachFlowShot("flow 2 listed")
        XCTAssertNil(C.tap(C.any(app, "drafts.done"), "Done"))

        let saved = app.buttons["1 Draft on This iPhone"].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5), "the offline page counts the draft")
        attachFlowShot("flow 3 counted")

        // The Mac comes back (its standby helper starts cmux).
        XCTAssertNil(C.tap(app.buttons["Start cmux"].firstMatch, "Start cmux"))
        let pill = C.any(app, "workspaces.draftsToSend")
        XCTAssertTrue(pill.waitForExistence(timeout: 15), "the waiting draft is offered once the Mac is back")
        XCTAssertTrue(pill.label.contains("1 Draft to Send"), "got \(pill.label)")
        attachFlowShot("flow 4 Mac back, draft to send")
        pill.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertNil(C.tap(C.any(app, "drafts.done"), "Done"))
        XCTAssertTrue(pill.waitForNonExistence(timeout: 5), "the capsule leaves once the drafts were seen")
    }

    /// With a Mac online, a draft goes to it as a new agent chat with the draft in its message box,
    /// and leaves Drafts once the workspace is made.
    @MainActor
    func testADraftStartsAnAgentChatWithItsText() {
        let app = launch(Self.online + ["-cmux-mobile-open-drafts"], env: Self.drafts(1))
        let row = Self.firstRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertNil(C.tap(C.any(app, "drafts.send").firstMatch, "Start Agent Chat"))
        // A menu's items keep their titles, not their identifiers. "web" is a folder of the sample Mac and
        // no workspace row's name.
        XCTAssertNil(C.tap(app.buttons["web"].firstMatch, "the web folder"))

        let field = C.any(app, "chat.composer.field")
        XCTAssertTrue(field.waitForExistence(timeout: 15), "the new agent chat opens")
        let value = (field.value as? String) ?? ""
        XCTAssertTrue(value.contains("Add retry with backoff"), "the draft is in the message box, got \(value)")
        attachFlowShot("flow 5 agent chat with the draft")
    }

    /// Clearing a draft's text deletes it: nothing blank is kept.
    @MainActor
    func testABlankDraftIsNotKept() {
        let app = launch(Self.offlineEmpty)
        XCTAssertNil(C.tap(app.buttons["Write a Draft"].firstMatch, "Write a Draft"))
        XCTAssertTrue(C.any(app, "drafts.editor").waitForExistence(timeout: 10))
        XCTAssertNil(C.tap(app.navigationBars.buttons.firstMatch, "Back"))
        XCTAssertTrue(C.any(app, "drafts.empty").waitForExistence(timeout: 5), "an untouched draft is not kept")
    }

    @MainActor
    private func attachFlowShot(_ name: String) {
        C.pause(0.6)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.lifetime = .keepAlways
        shot.name = "uistate~~\(Self.group)~~\(name)~~light"
        add(shot)
    }

    @MainActor
    private func launch(_ args: [String], env: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", "light"] + args
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        C.pause(2)
        pickTeamIfAsked(app)
        return app
    }
}
