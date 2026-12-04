import XCTest

/// Every chat on the Mac and every folder of it, from the phone (the folder browser and the Chats
/// list's device-index scenarios of the paged lab, `-cmux-mobile-paged-lab folders:…` and
/// `agentchats:…`): browse to any folder and start a chat there with any agent; resume a chat
/// cmux never ran; root, home and hidden files; a folder of 1,200 entries paged; a list of
/// 5,000 chats. Each look is shot in light and dark (`macfolders-<state>-<look>`).
final class MacChatsAndFoldersUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor private func open(_ lab: String, look: String = "light") -> PagedLabDriver {
        PagedLabDriver.launch(lab, extra: ["-cmux-mobile-gallery-appearance", look, "-cmux-mobile-paged-lab-clean"], test: self)
    }

    @MainActor private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id]
    }

    /// Scrolls the folder list until `id` is on screen and taps it.
    @MainActor private func tapRow(_ lab: PagedLabDriver, _ id: String) {
        let row = any(lab.app, id)
        let list = lab.app.collectionViews["folders.list"]
        for _ in 0..<12 where !(row.exists && row.isHittable) { list.swipeUp(velocity: .slow) }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no \(id)")
        row.tap()
    }

    /// Start a chat in an arbitrary folder: Home › Development › cmux, New Chat Here, Codex.
    @MainActor func testNewChatInAFolderBrowsedTo() {
        let lab = open("folders:home")
        tapRow(lab, "folders.row.Development")
        XCTAssertTrue(any(lab.app, "folders.crumb./Users/aziz/Development").waitForExistence(timeout: 10), "Development did not open")
        tapRow(lab, "folders.row.cmux")
        XCTAssertTrue(any(lab.app, "folders.crumb./Users/aziz/Development/cmux").waitForExistence(timeout: 10), "cmux did not open")
        lab.app.buttons["folders.newChatHere"].tap()
        let codex = any(lab.app, "agentChooser.harness.codex")
        XCTAssertTrue(codex.waitForExistence(timeout: 10), "the agent picker does not list Codex")
        // Every agent the Mac has is offered.
        for harness in ["claude", "gemini", "opencode"] {
            XCTAssertTrue(any(lab.app, "agentChooser.harness.\(harness)").exists, "the agent picker does not list \(harness)")
        }
        lab.attach("macfolders-agent-picker")
        codex.tap()
        lab.app.buttons["agentChooser.start"].tap()
        let started = lab.app.staticTexts["folders.started"]
        XCTAssertTrue(started.waitForExistence(timeout: 10), "New Chat Here started nothing")
        XCTAssertEqual(started.label, "codex in /Users/aziz/Development/cmux")
        lab.attach("macfolders-new-chat-started")
    }

    /// The places menu: Computer Root, then Home again, then hidden files on.
    @MainActor func testRootHomeAndHiddenFiles() {
        let lab = open("folders:home")
        XCTAssertTrue(any(lab.app, "folders.row.Development").waitForExistence(timeout: 10))
        XCTAssertFalse(any(lab.app, "folders.row..ssh").exists, "hidden files show before they are asked for")
        lab.app.buttons["folders.places"].tap()
        lab.app.buttons["folders.root"].tap()
        XCTAssertTrue(any(lab.app, "folders.row.Applications").waitForExistence(timeout: 10), "Computer Root did not open")
        XCTAssertFalse(any(lab.app, "folders.row..vol").exists)
        lab.attach("macfolders-root")
        lab.app.buttons["folders.places"].tap()
        lab.app.buttons["folders.home"].tap()
        XCTAssertTrue(any(lab.app, "folders.row.Development").waitForExistence(timeout: 10), "Home did not open")
        lab.app.buttons["folders.places"].tap()
        let hidden = lab.app.switches["folders.hidden"].exists ? lab.app.switches["folders.hidden"] : lab.app.buttons["folders.hidden"]
        hidden.tap()
        XCTAssertTrue(any(lab.app, "folders.row..ssh").waitForExistence(timeout: 10), "Show Hidden Files listed no hidden folder")
        lab.attach("macfolders-hidden")
    }

    /// A folder of 1,200 projects: the first page, then the rest as the list scrolls, to its end.
    @MainActor func testABigFolderPagesAsItScrolls() {
        let lab = open("folders:big")
        XCTAssertTrue(any(lab.app, "folders.row.cmux").waitForExistence(timeout: 10), "the folder did not open")
        let list = lab.app.collectionViews["folders.list"]
        // Past the first page (200 entries) means the next page was read.
        let past = any(lab.app, "folders.row.project-0230")
        for _ in 0..<60 where !past.exists { list.swipeUp(velocity: .fast) }
        XCTAssertTrue(past.waitForExistence(timeout: 10), "the folder's second page never came")
        lab.attach("macfolders-big-paged")
    }

    /// Resume a past chat: one cmux never ran (adopted as the Mac does), and one a session runs now (joined).
    @MainActor func testResumeAPastChatFromEveryChatOnTheMac() {
        let lab = open("agentchats:index")
        let past = any(lab.app, "agentChats.row.codex:0199-0001")
        XCTAssertTrue(past.waitForExistence(timeout: 10), "every chat on the Mac did not list")
        lab.attach("macfolders-chats-index")
        past.tap()
        let opened = lab.app.staticTexts["agentChats.gallery.opened"]
        XCTAssertTrue(opened.waitForExistence(timeout: 10), "the chat did not open")
        XCTAssertEqual(opened.label, "Resumed codex:0199-0001 (adopt) in this workspace")
        let running = any(lab.app, "agentChats.row.claude-code:0199-0000")
        running.tap()
        XCTAssertTrue(lab.app.staticTexts["Joined sess-0 for claude-code:0199-0000 in this workspace"].waitForExistence(timeout: 10),
                      "a running chat did not join its session")
    }

    /// 5,000 chats: older pages as the list scrolls.
    @MainActor func testHugeChatListPages() {
        let lab = open("agentchats:huge")
        XCTAssertTrue(any(lab.app, "agentChats.row.chat-0").waitForExistence(timeout: 10))
        let list = lab.app.collectionViews["agentChats.list"]
        let past = any(lab.app, "agentChats.row.chat-150")
        for _ in 0..<60 where !past.exists { list.swipeUp(velocity: .fast) }
        XCTAssertTrue(past.waitForExistence(timeout: 10), "the second page never came")
    }

    // MARK: Every look, light and dark

    @MainActor func testGalleryLight() { gallery("light") }
    @MainActor func testGalleryDark() { gallery("dark") }

    @MainActor private func gallery(_ look: String) {
        continueAfterFailure = true
        var missing: [String] = []
        func shot(_ lab: PagedLabDriver, _ state: String, when id: String, timeout: TimeInterval = 10) {
            let element = any(lab.app, id)
            if element.waitForExistence(timeout: timeout) {
                lab.settle(element)
                lab.attach("macfolders-\(state)-\(look)")
            } else {
                missing.append(state)
            }
        }
        for (lab, state, id) in [
            ("agentchats:empty", "chats-empty", "agentChats.list.empty"),
            ("agentchats:huge", "chats-huge", "agentChats.row.chat-0"),
            ("agentchats:index", "chats-index", "agentChats.row.claude-code:0199-0000"),
            ("folders:root", "folders-root", "folders.row.Applications"),
            ("folders:home", "folders-home", "folders.row.Development"),
            ("folders:hidden", "folders-hidden", "folders.row..ssh"),
            ("folders:big", "folders-big", "folders.row.cmux"),
            ("folders:empty", "folders-empty", "folders.list.empty"),
            ("folders:fail", "folders-failed", "folders.failed"),
        ] {
            let driver = open(lab, look: look)
            shot(driver, state, when: id)
            driver.app.terminate()
        }
        // A new chat in a folder: the agent picker over the folder, then the start.
        let driver = open("folders:home", look: look)
        if any(driver.app, "folders.row.Development").waitForExistence(timeout: 10) {
            driver.app.buttons["folders.newChatHere"].tap()
            shot(driver, "new-chat-picker", when: "agentChooser.harness.claude")
            if driver.app.buttons["agentChooser.start"].waitForExistence(timeout: 5) {
                driver.app.buttons["agentChooser.start"].tap()
                shot(driver, "new-chat-started", when: "folders.started")
            } else {
                missing.append("new-chat-started")
            }
        } else {
            missing.append("new-chat-picker")
        }
        XCTAssertTrue(missing.isEmpty, "states that did not show (\(look)): \(missing)")
    }
}
