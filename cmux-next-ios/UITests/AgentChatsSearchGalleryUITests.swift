import XCTest

/// CHATS-SEARCH's states on the Agent Chats gallery (`agentchats:search|oldmac|searchfail`,
/// AgentChatsGallery.swift), in light and dark, as named screenshots for the review report
/// (`search-<state>-<look>`). Typed with the keyboard, as a person types:
/// - typing: the words on their way, the edge waiting for the Mac (never "No Results" from rows held);
/// - far: the oldest of 10,000 chats ("Kumquat ledger migration") shown without paging to it;
/// - none: "No Results" after the Mac's one answer;
/// - many: a search with more than a page of matches (its edge offers more);
/// - archived: the Archived scope's matches (chats 1, 2 and 9000);
/// - oldmac: a Mac that can't search, where the list filters the pages it reads;
/// - failed: a Mac that doesn't answer the search, with Try Again at the edge.
/// A state that did not show is recorded as missing, so one slow state does not hide the others.
final class AgentChatsSearchGalleryUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testSearchLight() { search("light") }
    @MainActor func testSearchDark() { search("dark") }

    @MainActor
    private func search(_ look: String) {
        var missing: [String] = []
        func open(_ scenario: String) -> PagedLabDriver {
            PagedLabDriver.launch("agentchats:\(scenario)", extra: ["-cmux-mobile-gallery-appearance", look, "-cmux-mobile-paged-lab-clean"],
                                  test: self)
        }
        func any(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }
        func shot(_ lab: PagedLabDriver, _ state: String, when element: XCUIElement, timeout: TimeInterval = 10) {
            if element.waitForExistence(timeout: timeout) {
                lab.settle(element)
                lab.attach("search-\(state)-\(look)")
            } else {
                missing.append(state)
                lab.attach("search-\(state)-\(look)-missing")
            }
        }
        /// The search field, focused, with `text` typed into it (what was there is cleared first).
        func type(_ lab: PagedLabDriver, _ text: String) {
            let field = lab.app.searchFields.firstMatch
            guard field.waitForExistence(timeout: 10) else { return }
            field.tap()
            if let now = field.value as? String, !now.isEmpty, now != "Search chats" {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: now.count))
            }
            field.typeText(text)
        }

        // The Mac searches every chat: typing, the far match, No Results, many matches, Archived.
        var lab = open("search")
        if any(lab.app, "agentChats.row.seed-09999").waitForExistence(timeout: 15) {
            lab.attach("search-list-\(look)")
            type(lab, "kumq")
            lab.attach("search-typing-\(look)")
            type(lab, "kumquat")
            shot(lab, "far", when: any(lab.app, "agentChats.row.seed-00000"))
            type(lab, "zebra")
            shot(lab, "none", when: any(lab.app, "agentChats.list.empty"))
            type(lab, "profile startup")
            shot(lab, "many", when: any(lab.app, "agentChats.row.seed-09999"))
        } else {
            missing.append("search")
        }
        lab.app.terminate()

        // The Archived scope (its menu hides under the focused search field): opened on it with the
        // DEBUG launch hook, the Mac's archived chats 9000, 2 and 1.
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-paged-lab", "agentchats:search", "-cmux-mobile-gallery-appearance", look,
                                "-cmux-mobile-paged-lab-clean"]
        app.launchEnvironment["CMUX_MOBILE_AGENT_CHATS_QUERY"] = ""
        app.launchEnvironment["CMUX_MOBILE_AGENT_CHATS_SCOPE"] = "archived"
        app.launch()
        lab = PagedLabDriver(app: app, test: self)
        shot(lab, "archived", when: any(lab.app, "agentChats.row.seed-09000"), timeout: 15)
        lab.app.terminate()

        // An old Mac: the list filters the pages it reads (no search sent).
        lab = open("oldmac")
        if any(lab.app, "agentChats.row.seed-09999").waitForExistence(timeout: 15) {
            type(lab, "kumquat")
            shot(lab, "oldmac", when: any(lab.app, "agentChats.list.edge.loading"), timeout: 5)
        } else {
            missing.append("oldmac")
        }
        lab.app.terminate()

        // A Mac that doesn't answer: Try Again at the edge.
        lab = open("searchfail")
        if any(lab.app, "agentChats.row.seed-09999").waitForExistence(timeout: 15) {
            type(lab, "kumquat")
            shot(lab, "failed", when: any(lab.app, "agentChats.list.edge.failed"))
        } else {
            missing.append("searchfail")
        }
        lab.app.terminate()

        lab.record("search-\(look)", #"{"look":"\#(look)","missing":[\#(missing.map { "\"\($0)\"" }.joined(separator: ","))]}"#)
        XCTAssertTrue(missing.isEmpty, "states that did not show (\(look)): \(missing.joined(separator: ", "))")
    }
}
