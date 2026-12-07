import XCTest

/// The agent chat audit (I35): every state of the DEBUG agent chat gallery (`AgentChatGalleryRoot`,
/// CmuxMobileAgentChat), each in its own launch, light and dark, at the default text size and the
/// largest accessibility size. Screens only; it asserts no taste. The audit page is built from the
/// attachments, named `chatgallery__<scenario>__<size>__<appearance>`.
///
/// Environment (TEST_RUNNER_ prefix through xcodebuild): `CMUX_CHAT_GALLERY_ONLY=a,b` limits the
/// scenarios, `CMUX_CHAT_GALLERY_SIZES=default,ax5` and `CMUX_CHAT_GALLERY_LOOKS=light,dark` the matrix.
final class AgentChatGalleryUITests: XCTestCase {
    static let sizes: [String: String?] = ["default": nil, "ax5": "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testEveryState() {
        let env = ProcessInfo.processInfo.environment
        var ids = scenarioIDs().filter { !$0.hasPrefix("motion-") }
        // The Mac display-plan transcripts have their own tests (testMacPlanLight, testMacPlanDark) unless named here.
        if let only = list(env["CMUX_CHAT_GALLERY_ONLY"]) { ids = ids.filter(only.contains) } else { ids = ids.filter { !$0.hasPrefix("mac-") } }
        let sizes = list(env["CMUX_CHAT_GALLERY_SIZES"]) ?? ["default", "ax5"]
        let looks = list(env["CMUX_CHAT_GALLERY_LOOKS"]) ?? ["light", "dark"]
        XCTAssertFalse(ids.isEmpty, "the gallery lists its scenarios")
        for size in sizes {
            for look in looks {
                XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
                for id in ids { capture(id, size: size, look: look) }
            }
        }
    }

    /// The Mac's display-plan transcripts (I55, `mac-*`), as the chat opens and with every "Worked
    /// for" open, light and dark: the bottom of the chat, then a page at a time up to its top, for the
    /// side-by-side with the Mac pane's captures of the same transcripts. Attachments are named
    /// `macplan__<scenario>__<appearance>__p<page>` (page 0 is the bottom).
    /// Light and dark run as two tests, so a launch that times out on a busy host costs one look's
    /// frames, not both (an XCUIApplication launch failure ends its test).
    @MainActor
    func testMacPlanLight() { macPlan(looks: ["light"]) }

    @MainActor
    func testMacPlanDark() { macPlan(looks: ["dark"]) }

    @MainActor
    private func macPlan(looks: [String]) {
        let env = ProcessInfo.processInfo.environment
        var ids = scenarioIDs().filter { $0.hasPrefix("mac-") }
        if let only = list(env["CMUX_CHAT_GALLERY_ONLY"]) { ids = ids.filter(only.contains) }
        XCTAssertFalse(ids.isEmpty, "the gallery lists the Mac display-plan transcripts")
        for look in looks {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            for id in ids {
                let app = launch(id, size: "default", look: look)
                guard app.state == .runningForeground else { continue }
                Thread.sleep(forTimeInterval: 0.6)
                let chat = app.collectionViews.firstMatch
                var seen: Data?
                for page in 0..<14 {
                    // The list's own pixels say whether the last drag moved it (the clock may not).
                    let view = chat.exists ? chat.screenshot().pngRepresentation : nil
                    if page > 0, view == seen { break }
                    seen = view
                    shot(app, "macplan__\(id)__\(look)__p\(page)")
                    guard chat.exists else { break }
                    // A slow drag of most of a page, so pages overlap and nothing flings past.
                    chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
                        .press(forDuration: 0.05, thenDragTo: chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.82)))
                    Thread.sleep(forTimeInterval: 0.8)
                }
                app.terminate()
            }
        }
    }

    /// acpmux's notes in the transcript (compaction, failover, policy, host line; `notice-*`) and the
    /// retry line (`retrying*`), light and dark, default and largest text: the side-by-side with the
    /// Mac's `agent-pane.compaction-note` and `agent-pane.turn-retry` captures. Screens only.
    @MainActor
    func testNotices() {
        let ids = scenarioIDs().filter { $0.hasPrefix("notice-") || $0.hasPrefix("retrying") }
        XCTAssertFalse(ids.isEmpty, "the gallery lists the notice scenarios")
        for size in ["default", "ax5"] {
            for look in ["light", "dark"] {
                XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
                for id in ids { capture(id, size: size, look: look) }
            }
        }
    }

    /// A long prompt folded on twenty lines with Show more, opened by a tap, and opened from the
    /// start (`PromptFold`), light and dark, default and largest text. Screens only.
    @MainActor
    func testPromptFold() {
        for size in ["default", "ax5"] {
            for look in ["light", "dark"] {
                XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
                for id in ["user-pasted-log", "user-pasted-log-open", "user-long"] { capture(id, size: size, look: look) }
            }
        }
    }

    /// A disclosure row with nothing under it draws no chevron and opens nothing (Aziz, 2026-12-06:
    /// a chevron there sends the reader into nothing): a search that returned nothing is no enabled
    /// button and a tap on it shows no "No output." body, while the read under it still opens; a
    /// thought with no words yet takes no tap, and its line stays where it is when the words arrive.
    /// Native rows (default size) and SwiftUI rows (the largest text size), light and dark.
    @MainActor
    func testNothingToOpen() {
        func row(_ app: XCUIApplication, _ start: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch
        }
        for size in ["default", "ax5"] {
            for look in ["light", "dark"] {
                XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
                var app = launch("tool-nothing-to-open", size: size, look: look)
                let empty = row(app, "Searched")
                if empty.waitForExistence(timeout: 10) {
                    XCTAssertFalse(empty.elementType == .button && empty.isEnabled, "\(size) \(look): a call with no output is a button")
                    shot(app, "chatgallery__tool-nothing-to-open__\(size)__\(look)")
                    empty.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                    Thread.sleep(forTimeInterval: 1.2)
                    XCTAssertFalse(app.staticTexts["No output."].exists, "\(size) \(look): a call with no output opened")
                    shot(app, "chatgallery__tool-nothing-to-open-tapped__\(size)__\(look)")
                    let full = row(app, "Read")
                    XCTAssertTrue(full.exists && full.isEnabled, "\(size) \(look): the call with output is there to open")
                } else {
                    XCTFail("\(size) \(look): no row for the call with no output\n\(app.debugDescription)")
                }
                app.terminate()

                capture("thought-nothing-to-open", size: size, look: look)

                app = launch("thought-fills", size: size, look: look)
                let thinking = row(app, "Thinking")
                if thinking.waitForExistence(timeout: 3) {
                    let before = thinking.frame
                    XCTAssertFalse(thinking.elementType == .button && thinking.isEnabled, "\(size) \(look): a thought with no words is a button")
                    shot(app, "chatgallery__thought-fills-empty__\(size)__\(look)")
                    Thread.sleep(forTimeInterval: 4.5)
                    shot(app, "chatgallery__thought-fills-filled__\(size)__\(look)")
                    let after = row(app, "Thinking").frame
                    XCTAssertEqual(before.minY, after.minY, accuracy: 0.5, "\(size) \(look): the line moved when its words arrived")
                    XCTAssertEqual(before.minX, after.minX, accuracy: 0.5, "\(size) \(look): the line moved sideways when its words arrived")
                } else {
                    XCTFail("\(size) \(look): no Thinking line before its words\n\(app.debugDescription)")
                }
                app.terminate()
            }
        }
    }

    /// The animated states, for the recording (`video`): when each starts and ends (Unix seconds, the
    /// simulator shares the host's clock) goes into the `chatgallery-motion-times` attachment, so the
    /// run's video is cut per state.
    @MainActor
    func testMotion() {
        let env = ProcessInfo.processInfo.environment
        var ids = scenarioIDs().filter { $0.hasPrefix("motion-") }
        if let only = list(env["CMUX_CHAT_GALLERY_ONLY"]) { ids = ids.filter(only.contains) }
        let looks = list(env["CMUX_CHAT_GALLERY_LOOKS"]) ?? ["light"]
        var times: [String] = []
        func stamp(_ what: String, _ id: String, _ look: String) {
            let line = "\(what) \(id) \(look) \(String(format: "%.3f", Date().timeIntervalSince1970))"
            print("CMUX_CHAT_GALLERY_MOTION \(line)")
            times.append(line)
        }
        for look in looks {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            for id in ids {
                let app = launch(id, size: "default", look: look)
                stamp("start", id, look)
                if id == "motion-disclosure" {
                    toggleDisclosures(app)
                } else if id == "motion-permission" {
                    sleep(14)
                } else {
                    sleep(12)
                }
                stamp("end", id, look)
                shot(app, "chatgallery__\(id)__default__\(look)")
                app.terminate()
            }
        }
        let attachment = XCTAttachment(string: times.joined(separator: "\n"))
        attachment.name = "chatgallery-motion-times"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: Captures

    @MainActor
    private func capture(_ id: String, size: String, look: String) {
        let app = launch(id, size: size, look: look)
        guard app.state == .runningForeground else { return }
        let name = "chatgallery__\(id)__\(size)__\(look)"
        switch id {
        case "answer-streaming", "thought-streaming":
            // Mid-stream: part of the answer is in.
            Thread.sleep(forTimeInterval: 1.6)
        case "composer-focused", "composer-slash", "composer-mention", "working-stop":
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 6)
            dismissKeyboardIntro(app)
            Thread.sleep(forTimeInterval: 0.8)
        case "jump-to-bottom", "jump-running":
            scrollUp(app, swipes: 2)
        case "session-start", "earlier-history":
            // Their line is the transcript's first row.
            scrollUp(app, swipes: 8)
        default:
            Thread.sleep(forTimeInterval: 0.6)
        }
        shot(app, name)
        // Menus the composer and header open, on the states that show them.
        if id == "composer-draft" {
            let model = app.descendants(matching: .any)["agentChat.composer.model"]
            if model.waitForExistence(timeout: 3), model.isHittable {
                model.tap()
                Thread.sleep(forTimeInterval: 0.9)
                shot(app, "chatgallery__composer-model-menu__\(size)__\(look)")
                // The harness row opens the model list.
                let harness = app.descendants(matching: .any)["agentChat.composer.model.harness"]
                if harness.waitForExistence(timeout: 2), harness.isHittable {
                    harness.tap()
                    Thread.sleep(forTimeInterval: 0.9)
                    shot(app, "chatgallery__composer-model-list__\(size)__\(look)")
                }
            }
        }
        if id == "user-pasted-log" {
            // Show more opens the prompt in place; Show less folds it again.
            scrollUp(app, swipes: 3)
            shot(app, "chatgallery__user-pasted-log-top__\(size)__\(look)")
            let more = app.buttons["Show more"].firstMatch
            if more.waitForExistence(timeout: 3), more.isHittable {
                more.tap()
                Thread.sleep(forTimeInterval: 1.0)
                shot(app, "chatgallery__user-pasted-log-tapped__\(size)__\(look)")
                let less = app.buttons["Show less"].firstMatch
                if less.waitForExistence(timeout: 2) {
                    if !less.isHittable { app.swipeUp() }
                    if less.isHittable { less.tap() }
                    Thread.sleep(forTimeInterval: 1.0)
                    shot(app, "chatgallery__user-pasted-log-refolded__\(size)__\(look)")
                }
            }
        }
        if id == "session-start" {
            let more = app.buttons["More"].firstMatch
            if more.waitForExistence(timeout: 3), more.isHittable {
                more.tap()
                Thread.sleep(forTimeInterval: 0.9)
                shot(app, "chatgallery__header-more-menu__\(size)__\(look)")
            }
        }
        if id == "answer-short" {
            // The title menu (principal toolbar item): its accessibility label names the chat.
            let title = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Transport switch")).firstMatch
            if title.waitForExistence(timeout: 3), title.isHittable {
                title.tap()
                Thread.sleep(forTimeInterval: 0.9)
                shot(app, "chatgallery__header-title-menu__\(size)__\(look)")
            }
        }
        app.terminate()
    }

    @MainActor
    private func launch(_ id: String, size: String, look: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery", id, "-cmux-mobile-gallery-appearance", look]
        if let category = Self.sizes[size] ?? nil {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", category]
        }
        app.launch()
        let ready = app.descendants(matching: .any)["chatGallery.ready.\(id)"]
        if !ready.waitForExistence(timeout: 30) {
            XCTFail("\(id) (\(size), \(look)) never became ready")
        }
        return app
    }

    /// Opens and closes each disclosure on screen, top to bottom (thought, group, command, the diff's
    /// Show more). Not the edit's header: that opens the diff review screen.
    @MainActor
    private func toggleDisclosures(_ app: XCUIApplication) {
        sleep(2)
        let pattern = NSPredicate(format: "label MATCHES %@", "^(Thought|Read|Ran|Searched|Show).*")
        let found = app.descendants(matching: .any).matching(pattern)
        var labels: [String] = []
        for index in 0..<min(found.count, 12) {
            let element = found.element(boundBy: index)
            if element.isHittable, !labels.contains(element.label) { labels.append(element.label) }
        }
        print("CMUX_CHAT_GALLERY_MOTION disclosures \(labels)")
        for label in labels.prefix(4) {
            let element = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
            guard element.exists, element.isHittable else { continue }
            element.tap()
            sleep(2)
            if element.exists, element.isHittable { element.tap() }
            sleep(1)
        }
    }

    // MARK: Helpers

    @MainActor
    private func scrollUp(_ app: XCUIApplication, swipes: Int) {
        let list = app.collectionViews.firstMatch
        if list.waitForExistence(timeout: 5) {
            for _ in 0..<swipes { list.swipeDown(velocity: .fast) }
        }
        Thread.sleep(forTimeInterval: 1.2)
    }

    /// A new simulator's first keyboard shows the system's slide-to-type introduction over the
    /// app; it is not the app's, so it is dismissed before the capture.
    @MainActor
    private func dismissKeyboardIntro(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                Thread.sleep(forTimeInterval: 0.8)
                return
            }
        }
    }

    /// Every scenario the gallery lists, from its index screen.
    @MainActor
    private func scenarioIDs() -> [String] {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery"]
        app.launch()
        let ids = app.descendants(matching: .any)["chatGallery.ids"]
        guard ids.waitForExistence(timeout: 30), let value = ids.value as? String else {
            XCTFail("the gallery index has no scenario list\n\(app.debugDescription)")
            return []
        }
        app.terminate()
        print("CMUX_CHAT_GALLERY ids \(value)")
        return value.split(separator: ",").map(String.init)
    }

    private func list(_ value: String?) -> [String]? {
        guard let value, !value.isEmpty else { return nil }
        return value.split(separator: ",").map(String.init)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
