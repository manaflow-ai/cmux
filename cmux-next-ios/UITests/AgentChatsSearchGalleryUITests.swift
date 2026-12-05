import XCTest

/// CHATS-SEARCH's states on the Agent Chats gallery, the native `List` (`-cmux-mobile-paged-screen
/// agentchats:search|searchslow|searchoffline|oldmac|searchfail`, AgentChatsGallery.swift), in light
/// and dark, as named screenshots for the review report (`search-<state>-<look>`). Typed with the
/// keyboard, as a person types:
/// - list: 10,000 chats, the newest page held;
/// - typing: the words on their way, a spinner after the rows held that match (never "No Results" from them);
/// - far: the oldest of 10,000 chats ("Kumquat ledger migration") shown without paging to it;
/// - none: "No Results" after the Mac's one answer;
/// - many: more than a page of matches; Show Older Chats at their end reads the Mac's next page;
/// - archived: the Archived scope's matches (chats 1, 2 and 9000);
/// - slow: a Mac that takes 4 s: the rows held that match at once, then the Mac's;
/// - offline: a Mac that can't be reached: a spinner for a blip, the list's "Reconnecting to your
///   Mac…" line, then "Showing chats from earlier" over the rows held; with none held, the list's
///   words for an unreachable Mac in place of the matches; never a banner, never "No Results";
/// - oldmac: a Mac that can't search, where the list filters the pages it reads (Show Older Chats);
/// - failed: a Mac that refuses the search: its words and Try Again in place of the matches.
/// A state that did not show is recorded as missing, so one slow state does not hide the others.
final class AgentChatsSearchGalleryUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testSearchLight() { search("light") }
    @MainActor func testSearchDark() { search("dark") }
    /// The Mac can't be reached (about 50 s a look: the list's patience is 45 s).
    @MainActor func testSearchOfflineLight() { offline("light") }
    @MainActor func testSearchOfflineDark() { offline("dark") }

    // MARK: States

    @MainActor
    private func search(_ look: String) {
        var missing: [String] = []

        // The Mac searches every chat: typing, the far match, No Results, many matches, Archived.
        var app = open("search", look)
        if row(app, "seed-09999").waitForExistence(timeout: 15) {
            attach(app, "search-list-\(look)")
            type(app, "kumq")
            attach(app, "search-typing-\(look)")
            type(app, "kumquat")
            shot(app, "far", look, when: row(app, "seed-00000"), &missing)
            type(app, "zebra")
            shot(app, "none", look, when: any(app, "agentChats.empty"), &missing)
            type(app, "profile startup")
            shot(app, "many", look, when: row(app, "seed-09999"), &missing)
            // The end of the Mac's first page of matches: Show Older Chats reads its next.
            let more = app.buttons["agentChats.more"]
            dismissKeyboard(app)
            for _ in 0..<20 where !(more.exists && more.isHittable) { app.collectionViews["agentChats.list"].swipeUp(velocity: .fast) }
            shot(app, "many-end", look, when: more, &missing)
            if more.exists, more.isHittable {
                more.tap()
                // Match 101 (chat 9999 - 8 * 100 = 9199) is read with the Mac's second page.
                let next = row(app, "seed-09199")
                for _ in 0..<6 where !(next.exists && next.isHittable) { app.collectionViews["agentChats.list"].swipeUp(velocity: .slow) }
                shot(app, "many-older", look, when: next, &missing)
            }
        } else {
            missing.append("search")
        }
        app.terminate()

        // The Archived scope (its menu hides under the focused search field): opened on it with the
        // DEBUG launch hook, the Mac's archived chats 9000, 2 and 1.
        app = open("search", look, env: ["CMUX_MOBILE_AGENT_CHATS_QUERY": "", "CMUX_MOBILE_AGENT_CHATS_SCOPE": "archived"])
        shot(app, "archived", look, when: row(app, "seed-09000"), &missing, timeout: 15)
        app.terminate()

        // A slow Mac (4 s): the rows held that match show at once, with the spinner after them; then
        // the Mac's. "kumquat": none held, only the spinner, then the far match.
        app = open("searchslow", look)
        if row(app, "seed-09999").waitForExistence(timeout: 15) {
            type(app, "startup")
            shot(app, "slow-held", look, when: row(app, "seed-09999"), &missing, timeout: 2)
            type(app, "kumquat")
            shot(app, "slow-asking", look, when: any(app, "agentChats.searching"), &missing, timeout: 2)
            shot(app, "slow-answered", look, when: row(app, "seed-00000"), &missing, timeout: 10)
        } else {
            missing.append("searchslow")
        }
        app.terminate()

        // An old Mac: the list filters the pages it reads (no search sent); Show Older Chats reads more.
        app = open("oldmac", look)
        if row(app, "seed-09999").waitForExistence(timeout: 15) {
            type(app, "kumquat")
            shot(app, "oldmac", look, when: app.buttons["agentChats.more"], &missing, timeout: 5)
        } else {
            missing.append("oldmac")
        }
        app.terminate()

        // A Mac that refuses the search: its words and Try Again in place of the matches.
        app = open("searchfail", look)
        if row(app, "seed-09999").waitForExistence(timeout: 15) {
            type(app, "kumquat")
            shot(app, "failed", look, when: any(app, "agentChats.searchFailed"), &missing)
            // Rows held match "startup": they stay, the Mac's words close above them (the rows' header).
            type(app, "startup")
            shot(app, "failed-rows", look, when: any(app, "agentChats.searchFailed"), &missing)
        } else {
            missing.append("searchfail")
        }
        app.terminate()

        record("search-\(look)", look: look, missing: missing)
    }

    @MainActor
    private func offline(_ look: String) {
        var missing: [String] = []
        let app = open("searchoffline", look)
        if row(app, "seed-09999").waitForExistence(timeout: 15) {
            // Rows held match "startup": they stay, the line above them says what the list says.
            type(app, "startup")
            shot(app, "offline-blip", look, when: row(app, "seed-09999"), &missing, timeout: 3)
            XCTAssertFalse(any(app, "agentChats.reconnecting").exists, "a blip showed the reconnect line")
            XCTAssertFalse(any(app, "agentChats.empty").exists, "an unreachable Mac said No Results")
            shot(app, "offline-reconnecting", look, when: any(app, "agentChats.reconnecting"), &missing, timeout: 30)
            shot(app, "offline-stale", look, when: any(app, "agentChats.stale"), &missing, timeout: 60)
            XCTAssertTrue(row(app, "seed-09999").exists, "the rows held that match went while the Mac was away")
            // None held matches "kumquat": past the bound, the list's words in place of the matches.
            type(app, "kumquat")
            shot(app, "offline-none", look, when: any(app, "agentChats.searchFailed"), &missing, timeout: 70)
            XCTAssertFalse(any(app, "agentChats.empty").exists, "an unreachable Mac said No Results")
        } else {
            missing.append("searchoffline")
        }
        app.terminate()
        record("search-offline-\(look)", look: look, missing: missing)
    }

    // MARK: Helpers

    @MainActor
    private func open(_ scenario: String, _ look: String, env: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-paged-screen", "agentchats:\(scenario)", "-cmux-mobile-gallery-appearance", look]
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launch()
        return app
    }

    @MainActor private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }
    @MainActor private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement { any(app, "agentChats.row.\(id)") }

    /// The search field, focused, with `text` typed into it (what was there is cleared first).
    @MainActor
    private func type(_ app: XCUIApplication, _ text: String) {
        let field = app.searchFields.firstMatch
        guard field.waitForExistence(timeout: 10) else { return }
        field.tap()
        if let now = field.value as? String, !now.isEmpty, now != "Search chats" {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: now.count))
        }
        field.typeText(text)
    }

    /// The keyboard's Search key: the field keeps its words, the list gets the whole screen.
    @MainActor
    private func dismissKeyboard(_ app: XCUIApplication) {
        let search = app.keyboards.buttons["search"]
        if search.exists { search.tap() } else if app.keyboards.buttons["Search"].exists { app.keyboards.buttons["Search"].tap() }
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ state: String, _ look: String, when element: XCUIElement,
                      _ missing: inout [String], timeout: TimeInterval = 10) {
        if element.waitForExistence(timeout: timeout) {
            // Let the list's own animation finish before the frame.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: 0.6)
            attach(app, "search-\(state)-\(look)")
        } else {
            missing.append(state)
            attach(app, "search-\(state)-\(look)-missing")
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func record(_ name: String, look: String, missing: [String]) {
        let line = #"{"look":"\#(look)","missing":[\#(missing.map { "\"\($0)\"" }.joined(separator: ","))]}"#
        print("AGENTCHATS-SEARCH \(name) \(line)")
        let note = XCTAttachment(string: line)
        note.name = name
        note.lifetime = .keepAlways
        add(note)
        XCTAssertTrue(missing.isEmpty, "states that did not show (\(look)): \(missing.joined(separator: ", "))")
    }
}
