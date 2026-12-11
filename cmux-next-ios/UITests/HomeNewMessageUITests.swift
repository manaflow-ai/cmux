import XCTest

/// New Message (the Chief tab's "…" menu, Home's compose button until 2026-12-06) opens the
/// Mac's New Message as Messages' sheet (user request 2026-11-11). Walks every state with real
/// touches and keeps a screenshot of each (verify/new-message): the demo (`-cmux-mobile-demo
/// new-message`) has the Cloud Chief Atlas, the Mac's Chief, Builder and Reviewer, and a demo
/// team. Each test runs in light, then dark.
final class HomeNewMessageUITests: XCTestCase {
    /// No Cloud on the iPhone for now (CloudGate, Aziz 2026-12-03: "also remove everything cloud related
    /// on iOS. we will reimplement it at a much later time."): its teammates, typed addresses and invites are the Cloud's. Kept for when Cloud comes back;
    /// `NoCloudUITests` checks the app as it ships.
    override func setUpWithError() throws {
        throw XCTSkip("Cloud is removed from the iPhone app (CloudGate)")
    }

    override func setUp() {
        continueAfterFailure = true
    }

    enum Look: String, CaseIterable {
        case light, dark
        var device: XCUIDevice.Appearance { self == .dark ? .dark : .light }
    }

    @MainActor
    private func launch(_ demo: String = "new-message", look: Look, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", demo] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup(appearTimeout: 6)
        return app
    }

    @MainActor
    private func openSheet(_ app: XCUIApplication, _ look: Look) -> XCUIElement {
        XCTAssertTrue(app.buttons["conversation.header.trailing"].waitForExistence(timeout: 30), "the Chief tab's menu\n\(app.debugDescription)")
        attach(app, look, "00-home")
        XCTAssertTrue(app.openNewMessageFromChief(), "New Message from the Chief tab's menu\n\(app.debugDescription)")
        let to = app.textFields["conversation.compose.to"]
        XCTAssertTrue(to.waitForExistence(timeout: 10), "New Message's To: field\n\(app.debugDescription)")
        return to
    }

    /// New Message's message bar works before a conversation exists (user report 2026-11-13: the
    /// + and the microphone did nothing): the + opens the apps menu with Photos, a tap on the
    /// record button says to hold it, and the list scrolls under To: and the bar (native edge effect).
    @MainActor
    func testPlusAndRecordWorkBeforeAConversationExists() {
        for look in Look.allCases {
            // The record button is voice (UnfinishedFeature.voice, hidden in Release): on for this check.
            let app = launch(look: look, extra: ["-devswitch.features.voice", "on"])
            _ = openSheet(app, look)
            XCTAssertTrue(app.cells["conversation.compose.suggestion.chief:cloud"].waitForExistence(timeout: 10),
                          "the Chiefs\n\(app.debugDescription)")
            attach(app, look, "edge-00-rest")
            app.tables["conversation.compose.suggestions"].swipeUp()
            Self.pause(0.8)
            attach(app, look, "edge-01-scrolled-under-bars")
            app.tables["conversation.compose.suggestions"].swipeDown()
            Self.pause(0.6)

            let record = app.inNewMessage(.button, "conversation.composer.record")
            XCTAssertTrue(record.waitForExistence(timeout: 5), "record button\n\(app.debugDescription)")
            XCTAssertTrue(record.isHittable, "record button takes touches")
            record.tap()
            XCTAssertTrue(app.staticTexts["conversation.recording.holdHint"].waitForExistence(timeout: 3), "a tap shows the hold hint")
            attach(app, look, "mic-01-hold-hint")

            let plus = app.inNewMessage(.button, "conversation.composer.plus")
            XCTAssertTrue(plus.isEnabled, "the + is enabled")
            plus.tap()
            let photos = app.descendants(matching: .any)["conversation.apps.photo.on.rectangle"]
            XCTAssertTrue(photos.waitForExistence(timeout: 5), "the + opens the apps menu with Photos\n\(app.debugDescription)")
            let files = app.descendants(matching: .any)["conversation.apps.folder.fill"]
            XCTAssertTrue(files.exists, "the apps menu lists Files\n\(app.debugDescription)")
            // Camera shows only on a device with one (the simulator has none), as in a conversation.
            attach(app, look, "plus-01-apps-menu")
            files.tap()
            Self.pause(2.0)
            attach(app, look, "plus-03-files-picker")
            app.terminate()

            let again = launch(look: look)
            _ = openSheet(again, look)
            let plusAgain = again.inNewMessage(.button, "conversation.composer.plus")
            XCTAssertTrue(plusAgain.waitForExistence(timeout: 10), "the + after relaunch")
            plusAgain.tap()
            let photosAgain = again.descendants(matching: .any)["conversation.apps.photo.on.rectangle"]
            XCTAssertTrue(photosAgain.waitForExistence(timeout: 5), "apps menu again")
            photosAgain.tap()
            Self.pause(1.5)
            attach(again, look, "plus-02-photo-picker")
            again.terminate()
        }
    }

    /// A1–A4, A8, A9: the sheet, the sections before typing, typed matches, tokens, addresses and refusals.
    @MainActor
    func testSectionsTypingTokensAndRefusals() {
        for look in Look.allCases {
            let app = launch(look: look)
            let to = openSheet(app, look)
            XCTAssertTrue(app.cells["conversation.compose.suggestion.chief:cloud"].waitForExistence(timeout: 10),
                          "the Chiefs before anything is typed\n\(app.debugDescription)")
            XCTAssertTrue(app.cells["conversation.compose.section.Chiefs"].exists, "Chiefs section")
            XCTAssertTrue(app.cells["conversation.compose.action.newChief"].exists, "New Chief row")
            XCTAssertTrue(app.cells["conversation.compose.suggestion.team:user_demo_grace"].waitForExistence(timeout: 5), "the team")
            // N3: two Chiefs named Builder on the same Mac tell apart by their last activity.
            let builders = app.cells.matching(NSPredicate(format: "label == %@", "Builder"))
            XCTAssertEqual(builders.count, 2, "both Builder Chiefs listed")
            if builders.count == 2 {
                let lines = (0..<2).map { builders.element(boundBy: $0).value as? String ?? "" }
                XCTAssertTrue(lines.allSatisfy { $0.contains("Active") }, "look-alike Chiefs get their last activity: \(lines)")
                XCTAssertNotEqual(lines[0], lines[1], "the two Builder rows read differently")
            }
            attach(app, look, "01-sheet-empty-sections")
            // A2: the Team section under the Chiefs (the list scrolls above the message bar).
            app.tables["conversation.compose.suggestions"].swipeUp()
            Self.pause(0.6)
            XCTAssertTrue(app.cells["conversation.compose.section.Team"].isHittable, "Team section on screen")
            attach(app, look, "01b-team-section")
            app.tables["conversation.compose.suggestions"].swipeDown()

            // A3: typing finds by word start.
            to.typeText("ho")
            XCTAssertTrue(app.cells["conversation.compose.suggestion.team:user_demo_grace"].waitForExistence(timeout: 5),
                          "Grace Hopper for \"ho\"\n\(app.debugDescription)")
            XCTAssertFalse(app.cells["conversation.compose.section.Chiefs"].exists, "typing replaces the sections")
            attach(app, look, "02-typed-matches")

            // A4: a pick is a token; the sections stay away while someone is chosen.
            app.cells["conversation.compose.suggestion.team:user_demo_grace"].tap()
            XCTAssertTrue(app.buttons["conversation.compose.token.c:team:user_demo_grace"].waitForExistence(timeout: 5)
                          || app.otherElements["conversation.compose.token.c:team:user_demo_grace"].exists,
                          "Grace's token\n\(app.debugDescription)")
            attach(app, look, "03-token-blank-page")

            // A3: a typed email: the address row, then Invite … to Manaflow.
            to.typeText("new.person@example.com")
            XCTAssertTrue(app.cells["conversation.compose.suggestion.address:new.person@example.com"].waitForExistence(timeout: 5),
                          "the address row\n\(app.debugDescription)")
            XCTAssertTrue(app.cells["conversation.compose.action.inviteToTeam:new.person@example.com"].exists, "Invite to the team row")
            attach(app, look, "04-typed-email-invite")
            app.cells["conversation.compose.action.inviteToTeam:new.person@example.com"].tap()
            XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5), "Invite asks first")
            attach(app, look, "05-invite-to-team-confirm")
            app.alerts.firstMatch.buttons["Cancel"].tap()

            // Clear the typed address; then A4: Backspace on an empty field selects Grace, the next deletes her.
            clearTo(to)
            to.typeText(XCUIKeyboardKey.delete.rawValue)
            let grace = app.descendants(matching: .any)["conversation.compose.token.c:team:user_demo_grace"].firstMatch
            XCTAssertTrue(grace.exists, "Grace still a token after the first Backspace")
            XCTAssertTrue(grace.isSelected, "the first Backspace selects the last token")
            attach(app, look, "05b-backspace-selects-token")
            to.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertFalse(grace.waitForExistence(timeout: 1), "the second Backspace deletes it")
            attach(app, look, "05c-backspace-deletes-token")

            // A4: Return on a name nobody has is a red token; A8: Send then says why under To:.
            to.typeText("zzz\n")
            attach(app, look, "06-red-token")
            let body = app.inNewMessage(.textView, "conversation.composer.text")
            body.tap()
            body.typeText("Hello")
            app.inNewMessage(.button, "conversation.composer.send").tap()
            let notice = app.staticTexts["conversation.compose.notice"]
            XCTAssertTrue(notice.waitForExistence(timeout: 5), "the refusal line\n\(app.debugDescription)")
            XCTAssertTrue(notice.label.contains("zzz"), "names the red token: \(notice.label)")
            attach(app, look, "07-refusal-red-token")

            // A8: a Mac Chief and a teammate cannot be a Cloud group.
            to.tap()
            to.typeText(XCUIKeyboardKey.delete.rawValue)
            to.typeText(XCUIKeyboardKey.delete.rawValue)
            to.typeText("Builder")
            app.cells["conversation.compose.suggestion.chief:mac:conv-builder"].firstMatch.tap()
            to.typeText("Ada")
            app.cells["conversation.compose.suggestion.team:user_demo_ada"].firstMatch.tap()
            body.tap()
            app.inNewMessage(.button, "conversation.composer.send").tap()
            XCTAssertTrue(notice.waitForExistence(timeout: 5), "the group refusal line\n\(app.debugDescription)")
            attach(app, look, "08-refusal-mac-chief-group")

            // A9: the X closes New Message; nothing was sent.
            app.buttons["conversation.compose.cancel"].tap()
            XCTAssertTrue(app.textFields["conversation.compose.to"].waitForNonExistence(timeout: 5), "back on Chief")
            attach(app, look, "09-closed")
            app.terminate()
        }
    }

    /// A5, A6: one Chief chosen shows its conversation under To:; a send there opens it on the Chief
    /// tab. The Mac's Chief: the demo's main Chief is the Cloud Chief Atlas, whose conversation is the
    /// Chief tab's root under the sheet (``testTheMainChiefSendsToTheChiefRoot``).
    @MainActor
    func testExistingChiefConversationAndSend() {
        for look in Look.allCases {
            let app = launch(look: look)
            let to = openSheet(app, look)
            // Typed text in the sheet's composer moves into the Chief's own message box.
            let body = app.inNewMessage(.textView, "conversation.composer.text")
            XCTAssertTrue(body.waitForExistence(timeout: 5))
            body.tap()
            body.typeText("Status of the nightly?")
            attach(app, look, "10-body-typed-before-recipient")
            to.tap()
            let macChief = app.cells["conversation.compose.suggestion.chief:mac"]
            XCTAssertTrue(macChief.waitForExistence(timeout: 5)
                          || { to.typeText("Chief"); return macChief.waitForExistence(timeout: 5) }(),
                          "the Mac's Chief row\n\(app.debugDescription)")
            macChief.tap()
            let existing = app.otherElements["conversation.compose.existing"]
            XCTAssertTrue(existing.waitForExistence(timeout: 10), "the Mac Chief's conversation under To:\n\(app.debugDescription)")
            Self.pause(1.5)
            attach(app, look, "11-existing-chief-conversation")
            // Remove the token (the Chief's message box took the keyboard): tap it, then Delete.
            let token = app.descendants(matching: .any)["conversation.compose.token.c:chief:mac"].firstMatch
            if token.exists { token.tap() } else { to.tap() }
            app.typeText(XCUIKeyboardKey.delete.rawValue)
            if app.otherElements["conversation.compose.existing"].exists { app.typeText(XCUIKeyboardKey.delete.rawValue) }
            Self.pause(0.8)
            attach(app, look, "12-token-removed-blank-page")
            app.typeText("Chief")
            app.cells["conversation.compose.suggestion.chief:mac"].firstMatch.tap()
            XCTAssertTrue(existing.waitForExistence(timeout: 10))
            Self.pause(1.0)
            // Send in the Chief's own message box.
            let send = existing.buttons["conversation.composer.send"].firstMatch
            let field = existing.textViews["conversation.composer.text"].firstMatch
            // The text typed before the token moved with it and came back after it (the box's
            // value is its placeholder while empty).
            XCTAssertTrue((field.value as? String ?? "").contains("nightly"),
                          "the typed text stayed through the token's removal: \(field.value ?? "")")
            if !(field.value as? String ?? "").contains("nightly") {
                field.tap()
                field.typeText("Status of the nightly?")
            }
            // Send shows once the field holds the text (empty, the same slot is the microphone).
            _ = field.waitForExistence(timeout: 5)
            let typed = expectation(for: NSPredicate(format: "value CONTAINS %@", "nightly"), evaluatedWith: field)
            _ = XCTWaiter().wait(for: [typed], timeout: 5)
            attach(app, look, "13-existing-typed")
            // The bottom edge: drag the transcript down a little so its newest bubbles sit behind the
            // message box (the soft scroll edge effect there), then let it settle.
            let transcript = existing.collectionViews.firstMatch
            if transcript.exists {
                transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                    .press(forDuration: 0.05, thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
                Self.pause(0.8)
                attach(app, look, "13b-under-message-box")
            }
            if send.waitForExistence(timeout: 5) { send.tap() }
            // The sheet goes; the Mac Chief's conversation is pushed over the Chief tab's root, with the message.
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Status of the nightly?")).firstMatch
                .waitForExistence(timeout: 10), "the message in the Chief conversation\n\(app.debugDescription)")
            XCTAssertFalse(app.textFields["conversation.compose.to"].exists, "New Message closed")
            Self.pause(1.0)
            attach(app, look, "14-sent-chief-conversation-on-home")
            // The same bottom edge on the Chief's own screen (the last transcript: the root's is under it).
            let homeTranscript = app.collectionViews.element(boundBy: max(0, app.collectionViews.count - 1))
            if homeTranscript.exists {
                homeTranscript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                    .press(forDuration: 0.05, thenDragTo: homeTranscript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
                Self.pause(0.8)
                attach(app, look, "14b-home-under-message-box")
            }
            app.terminate()
        }
    }

    /// The main Chief chosen: its conversation is the Chief tab's root, already on screen under the
    /// sheet, so New Message stays on its blank page (a second screen of one conversation would take
    /// its updates) and a send there lands in the root's conversation as the sheet goes.
    @MainActor
    func testTheMainChiefSendsToTheChiefRoot() {
        for look in Look.allCases {
            let app = launch(look: look)
            let to = openSheet(app, look)
            let atlas = app.cells["conversation.compose.suggestion.chief:cloud"]
            XCTAssertTrue(atlas.waitForExistence(timeout: 10), "the main Chief's row\n\(app.debugDescription)")
            atlas.tap()
            XCTAssertTrue(app.descendants(matching: .any)["conversation.compose.token.c:chief:cloud"].firstMatch.waitForExistence(timeout: 5),
                          "the main Chief's token\n\(app.debugDescription)")
            XCTAssertFalse(app.otherElements["conversation.compose.existing"].waitForExistence(timeout: 2),
                           "no second copy of the root's conversation under To:")
            attach(app, look, "14c-main-chief-blank-page")
            let body = app.inNewMessage(.textView, "conversation.composer.text")
            XCTAssertTrue(body.waitForExistence(timeout: 5), "New Message's own message box\n\(app.debugDescription)")
            body.tap()
            body.typeText("Morning check-in")
            app.inNewMessage(.button, "conversation.composer.send").tap()
            XCTAssertTrue(to.waitForNonExistence(timeout: 10), "New Message closed")
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Morning check-in")).firstMatch
                .waitForExistence(timeout: 10), "the message in the root's conversation\n\(app.debugDescription)")
            XCTAssertTrue(app.tabBars.buttons["Chief"].waitForExistence(timeout: 5) && app.tabBars.buttons["Chief"].isSelected,
                          "back on the Chief tab's root, its tab bar shown")
            Self.pause(1.0)
            attach(app, look, "14d-main-chief-sent-on-root")
            app.terminate()
        }
    }

    /// A7, A8: a teammate on the blank page; Send with nobody in To:.
    @MainActor
    func testBlankPageSendAndNobodyInTo() {
        for look in Look.allCases {
            let app = launch(look: look)
            let to = openSheet(app, look)
            let body = app.inNewMessage(.textView, "conversation.composer.text")
            body.tap()
            body.typeText("Lunch?")
            app.inNewMessage(.button, "conversation.composer.send").tap()
            let notice = app.staticTexts["conversation.compose.notice"]
            XCTAssertTrue(notice.waitForExistence(timeout: 5), "Add someone in To: first.\n\(app.debugDescription)")
            // A8: the line is seen, above the Chiefs list (never under it).
            XCTAssertTrue(notice.isHittable, "the refusal line is on screen")
            let firstSection = app.cells["conversation.compose.section.Chiefs"]
            if firstSection.exists {
                XCTAssertLessThanOrEqual(notice.frame.maxY, firstSection.frame.minY + 1, "the list starts under the refusal line")
            }
            attach(app, look, "15-refusal-nobody-in-to")
            to.typeText("Grace")
            app.cells["conversation.compose.suggestion.team:user_demo_grace"].firstMatch.tap()
            XCTAssertFalse(app.otherElements["conversation.compose.existing"].waitForExistence(timeout: 1.5),
                           "a teammate starts on the blank page")
            attach(app, look, "16-teammate-blank-page")
            body.tap()
            app.inNewMessage(.button, "conversation.composer.send").tap()
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Lunch?")).firstMatch
                .waitForExistence(timeout: 10), "the new conversation with its first message\n\(app.debugDescription)")
            // A new conversation with Grace: her name, only the first message, no Chief in it.
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "BUILD SUCCEEDED")).firstMatch.exists,
                           "no Chief transcript in a new conversation with a teammate")
            XCTAssertFalse(app.alerts.firstMatch.exists, "no Chief alert prompt for a conversation with people")
            Self.pause(1.0)
            attach(app, look, "17-sent-new-conversation")
            app.terminate()
        }
    }

    /// A10, N1, N2: New Chief's prompt; the Mac-only account (Mac Chief first, Invite for a team of one).
    @MainActor
    func testNewChiefAndMacOnlyInvite() {
        for look in Look.allCases {
            var app = launch(look: look)
            _ = openSheet(app, look)
            let newChief = app.cells["conversation.compose.action.newChief"]
            XCTAssertTrue(newChief.waitForExistence(timeout: 10), "New Chief row\n\(app.debugDescription)")
            // The list runs under the message bar (native edge effect): bring the row above it.
            Self.scrollAbove(app, newChief)
            newChief.tap()
            XCTAssertTrue(app.alerts["New Chief"].waitForExistence(timeout: 8), "New Chief's prompt on Home\n\(app.debugDescription)")
            attach(app, look, "18-new-chief-prompt")
            app.alerts["New Chief"].buttons["Cancel"].tap()
            app.terminate()

            app = launch("new-message-mac-only", look: look)
            _ = openSheet(app, look)
            let macChief = app.cells["conversation.compose.suggestion.chief:mac"]
            XCTAssertTrue(macChief.waitForExistence(timeout: 10), "the Mac Chief leads\n\(app.debugDescription)")
            XCTAssertTrue((macChief.value as? String ?? "").contains("Main"), "tagged Main: \(macChief.value ?? "")")
            let invite = app.cells["conversation.compose.action.invite"]
            XCTAssertTrue(invite.waitForExistence(timeout: 5), "Invite for a team of one\n\(app.debugDescription)")
            // N2: the Invite row on screen, above the message bar the list runs under.
            Self.scrollAbove(app, invite)
            Self.pause(0.6)
            XCTAssertTrue(invite.isHittable, "the Invite row is on screen")
            attach(app, look, "19-mac-only-invite")
            invite.tap()
            // The share sheet up (its list of apps), not mid-animation.
            let share = app.otherElements["ActivityListView"].firstMatch
            XCTAssertTrue(share.waitForExistence(timeout: 8) || app.navigationBars["UIActivityContentView"].waitForExistence(timeout: 2),
                          "the Invite share sheet\n\(app.debugDescription)")
            Self.pause(1.0)
            attach(app, look, "20-invite-share-sheet")
            // Every app the system offers for the link (the share sheet's More).
            let more = app.buttons["More"].firstMatch
            if more.waitForExistence(timeout: 3) {
                more.tap()
                Self.pause(1.5)
                attach(app, look, "20b-invite-share-more")
            }
            app.terminate()
        }
    }

    /// L4: the largest accessibility text size: rows grow with the text and never overlap.
    @MainActor
    func testAccessibilityTextSize() {
        let app = launch(look: .light, extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        _ = openSheet(app, .light)
        // The system's one-time slide-to-type tip covers the keyboard on a fresh simulator.
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 2) { tip.tap() }
        let atlas = app.cells["conversation.compose.suggestion.chief:cloud"]
        let chief = app.cells["conversation.compose.suggestion.chief:mac"]
        XCTAssertTrue(atlas.waitForExistence(timeout: 10) && chief.exists, "rows at AX size\n\(app.debugDescription)")
        XCTAssertGreaterThan(atlas.frame.height, 80, "the row grew with the text: \(atlas.frame)")
        XCTAssertLessThanOrEqual(atlas.frame.maxY, chief.frame.minY + 1, "rows do not overlap")
        Self.pause(1.0)
        attach(app, .light, "21-ax5-sheet")
        app.terminate()
    }

    /// A11: Forward from a Chief's select mode opens the same New Message, with the draft.
    @MainActor
    func testForwardOpensNewMessage() {
        for look in Look.allCases {
            let app = launch("new-message-forward", look: look)
            let to = app.textFields["conversation.compose.to"]
            XCTAssertTrue(to.waitForExistence(timeout: 30), "New Message from Forward\n\(app.debugDescription)")
            XCTAssertTrue(app.cells["conversation.compose.section.Chiefs"].waitForExistence(timeout: 10), "the Mac's sections")
            let body = app.inNewMessage(.textView, "conversation.composer.text")
            XCTAssertFalse((body.value as? String ?? "").isEmpty, "the forwarded text is the draft")
            Self.pause(0.8)
            attach(app, look, "22-forward-new-message")
            app.terminate()
        }
    }

    // MARK: Helpers

    private func clearTo(_ field: XCUIElement) {
        let text = field.value as? String ?? ""
        guard !text.isEmpty, text != "To:" else { return }
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count))
    }

    /// The list runs under the message bar: swipe until `row` sits wholly above the bar.
    @MainActor
    static func scrollAbove(_ app: XCUIApplication, _ row: XCUIElement) {
        let bar = app.inNewMessage(.button, "conversation.composer.plus")
        for _ in 0..<4 {
            guard bar.exists, row.exists, row.frame.maxY > bar.frame.minY - 4 else { return }
            app.tables["conversation.compose.suggestions"].swipeUp()
            pause(0.6)
        }
    }

    static func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func attach(_ app: XCUIApplication, _ look: Look, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "\(look.rawValue)-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
