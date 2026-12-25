import XCTest

/// All-UI-states capture, part 2: the Chief tab (its root is the main Chief's conversation; it was
/// Home, a list of the Mac's conversations, until 2026-12-06), the Chief conversation and its
/// pages, Cloud chats, and Chief calls. See `UIStateCapture.swift`.
final class AllUIStatesHomeCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    @MainActor
    func testHome() {
        let g = "3 Chief tab"
        capture([
            Scene(group: g, id: "chief-tab-root", args: ["-cmux-mobile-tab", "chief"], settle: 4),
            Scene(group: g, id: "chief-tab-menu", args: ["-cmux-mobile-tab", "chief"], settle: 4) { app in
                C.tap(app.buttons["conversation.header.trailing"].firstMatch, "conversation menu")
            },
            // The Mac's list seeded: Other Chiefs and Conversations in the menu.
            Scene(group: g, id: "chief-tab-menu-other-chiefs", args: ["-cmux-mobile-demo", "new-message-mac-only"], settle: 4) { app in
                C.tap(app.buttons["conversation.header.trailing"].firstMatch, "conversation menu")
            },
            Scene(group: g, id: "chief-tab-menu-conversations", args: ["-cmux-mobile-demo", "new-message-mac-only"], settle: 4) { app in
                C.steps([
                    { C.tap(app.buttons["conversation.header.trailing"].firstMatch, "conversation menu") },
                    { C.tap(C.label(app, contains: "Conversations"), "Conversations submenu") },
                ])
            },
            Scene(group: g, id: "chief-tab-new-message", args: ["-cmux-mobile-demo", "new-message-mac-only"], settle: 4) { app in
                C.steps([
                    { C.tap(app.buttons["conversation.header.trailing"].firstMatch, "conversation menu") },
                    { C.tap(C.label(app, contains: "New Message"), "New Message item") },
                ])
            },
            Scene(group: g, id: "chief-tab-teams-drawer", args: ["-cmux-mobile-tab", "chief"], settle: 4) { app in
                C.tap(C.any(app, "chief.teams"), "Teams")
            },
            Scene(group: g, id: "chief-tab-mac-offline", args: ["-cmux-mobile-tab", "chief", "-cmux-mobile-banner-demo", "mac-offline"], settle: 4),
            Scene(group: g, id: "chief-tab-reconnecting", args: ["-cmux-mobile-tab", "chief", "-cmux-mobile-banner-demo", "reconnecting"], settle: 4),
            Scene(group: g, id: "chief-tab-phone-offline", args: ["-cmux-mobile-tab", "chief", "-cmux-mobile-banner-demo", "offline"], settle: 4),
            Scene(group: g, id: "chief-tab-signed-out", args: ["-cmux-mobile-tab", "chief", "-cmux-mobile-banner-demo", "signed-out"], settle: 4),
            Scene(group: g, id: "chief-tab-pairing", args: ["-cmux-mobile-tab", "chief", "-cmux-mobile-banner-demo", "pairing"], settle: 4),
            Scene(group: g, id: "chief-tab-no-mac", args: ["-cmux-mobile-demo", "chief-no-mac"], settle: 4),
            Scene(group: g, id: "chief-tab-unavailable", args: ["-cmux-mobile-demo", "chief-unavailable"], settle: 4),
            Scene(group: g, id: "chief-tab-keyboard", args: ["-cmux-mobile-tab", "chief"], settle: 4) { app in
                C.showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer")
            },
            Scene(group: g, id: "home-couldnt-load-retry", args: ["-cmux-mobile-recovery-gallery", "home"]),
            Scene(group: g, id: "cloud-chats-gallery", args: ["-cmux-mobile-recovery-gallery", "cloud"]),
            Scene(group: g, id: "cloud-chats-gallery-scrolled", args: ["-cmux-mobile-recovery-gallery", "cloud"]) { app in
                C.scrollDown(app, times: 2)
            },
        ])
    }

    @MainActor
    func testChief() {
        let g = "4 Chief"
        capture([
            Scene(group: g, id: "chief-conversation", args: ["-cmux-mobile-demo", "chief-open"], settle: 5),
            Scene(group: g, id: "chief-compose-keyboard", args: ["-cmux-mobile-tab", "chief"]) { app in
                C.showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer")
            },
            Scene(group: g, id: "chief-draft-typed", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.steps([
                    { C.showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer") },
                    { app.typeText("Can you check the nightly build and tell me what broke?"); return nil },
                ])
            },
            Scene(group: g, id: "chief-long-draft", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.steps([
                    { C.showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer") },
                    { app.typeText(String(repeating: "A long message that wraps over many lines in the composer. ", count: 8)); return nil },
                ])
            },
            Scene(group: g, id: "chief-sent-typing", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.steps([
                    { C.showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer") },
                    { app.typeText("Status?"); return nil },
                    { C.tap(app.buttons["conversation.composer.send"], "send") },
                ])
            },
            Scene(group: g, id: "chief-demo", args: ["-cmux-mobile-demo", "chief"], settle: 0,
                  frames: [("chief-demo-opened", 6.0), ("chief-demo-reply", 12.0), ("chief-demo-tapback", 17.0)]),
            Scene(group: g, id: "chief-parity", args: ["-cmux-mobile-demo", "chief-parity"], settle: 0,
                  frames: [("chief-compose-up", 5.0), ("chief-photo-attach", 11.0), ("chief-photos-drawer", 15.0)]),
            Scene(group: g, id: "chief-message-actions", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.longPress(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.message.'")).element(boundBy: 2), "a message")
            },
            Scene(group: g, id: "chief-reply-thread", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                let quote = app.descendants(matching: .any)["conversation.message.msg_local_7"].firstMatch
                guard quote.waitForExistence(timeout: 10) else { return "no message msg_local_7" }
                _ = C.swipeRight(quote, "message")
                if app.otherElements["conversation.replyThread"].waitForExistence(timeout: 3) { return nil }
                _ = C.swipeLeft(quote, "message")
                return C.wait(app.otherElements["conversation.replyThread"], "reply thread", timeout: 5)
            },
            Scene(group: g, id: "chief-plus-menu", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.tap(C.any(app, "conversation.composer.plus"), "composer plus")
            },
            // Chief has no Send with effect: a long press on Send sends, no effect picker.
            Scene(group: g, id: "chief-send-long-press", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.steps([
                    { C.showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer") },
                    { app.typeText("Ship it"); return nil },
                    { C.longPress(app.buttons["conversation.composer.send"], "send") },
                ])
            },
            Scene(group: g, id: "chief-details-header", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.tap(C.any(app, "conversation.header.name"), "header name")
            },
            Scene(group: g, id: "chief-question-bar", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.wait(C.any(app, "chief.question.bar"), "question bar")
            },
            Scene(group: g, id: "chief-question-sheet", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.tap(C.any(app, "chief.question.bar"), "question bar")
            },
            Scene(group: g, id: "chief-initial-loading", args: ["-cmux-mobile-demo", "chief-open", "-cmux-mobile-chief-slow-history"], settle: 2.2),
            Scene(group: g, id: "chief-working", args: ["-cmux-mobile-demo", "chief-open", "-cmux-mobile-chief-live"], settle: 5),
            Scene(group: g, id: "chief-stale-try-again", args: ["-cmux-mobile-demo", "chief-open", "-cmux-mobile-chief-stale-demo"], settle: 5),
            Scene(group: g, id: "chief-settings-page", args: ["-cmux-mobile-demo", "chief-settings"], settle: 7),
            Scene(group: g, id: "chief-settings-scrolled", args: ["-cmux-mobile-demo", "chief-settings"], settle: 7) { app in
                C.scrollDown(app, times: 2)
            },
            Scene(group: g, id: "chief-colors-sheet", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                C.steps([{ C.tap(app.buttons["conversation.header.trailing"].firstMatch, "conversation menu") },
                         { C.tap(C.label(app, contains: "Chat Colors"), "Chat Colors item") }])
            },
            Scene(group: g, id: "chief-call-scope-settings", args: ["-cmux-mobile-demo", "call-scope", "-devswitch.features.chiefCalls", "on"], settle: 6),
            Scene(group: g, id: "chief-call-live", args: ["-cmux-mobile-demo", "call-scope", "-devswitch.features.chiefCalls", "on"], env: ["CMUX_MOBILE_CALL_DEMO": "hold"], settle: 6) { app in
                C.steps([
                    { C.tap(app.buttons["chief.settings.call"].firstMatch, "Call Chief") },
                    { _ = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"].firstMatch.waitForExistence(timeout: 4)
                      let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"].firstMatch
                      if allow.exists { allow.tap() }
                      return C.wait(C.any(app, "chief.call"), "call screen", timeout: 10) },
                ])
            },
            Scene(group: g, id: "chief-call-no-key", args: ["-cmux-mobile-demo", "call-scope", "-devswitch.features.chiefCalls", "on"], settle: 6) { app in
                C.tap(app.buttons["chief.settings.call"].firstMatch, "Call Chief")
            },
            Scene(group: g, id: "message-about-sheet", args: ["-cmux-mobile-tab", "workspaces"]) { app in
                C.steps([
                    { C.longPress(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
                    { C.tap(C.label(app, contains: "Mention in Chief"), "Mention in Chief item") },
                ])
            },
        ])
    }
}
