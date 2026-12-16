import XCTest

/// Aziz, 2026-12-15: "hide the reactions UX from chief on iOS. Since reactions dont contribute
/// anything for the user." The tapback strip (heart, thumbs up, thumbs down, Ha ha, !!, ?) is gone
/// from Chief on the iPhone, and so are the badges reactions leave on bubbles:
///
/// - A hold on a message lifts it with its menu (Reply, Copy, ...) and no strip above it.
/// - A double tap on a message opens nothing.
/// - A message someone reacted to elsewhere (the demo history's msg_local_6 carries my heart from
///   another device) draws no badge and speaks no reaction.
/// - Chief's own tapback on a message I send ("thanks!" earns a heart from the demo Chief) draws
///   no badge either.
///
/// Light and dark; every state is attached as a screenshot named `notapbacks~~<look>-<step>`.
final class ChiefNoTapbacksUITests: XCTestCase {
    static let reacted = "conversation.message.msg_local_6"
    /// What a look found wrong. Each check records here and the look goes on, so a run on a build
    /// that still has tapbacks attaches every frame (the strip, the double tap) before it fails.
    private var misses: [String] = []

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    /// The hold's menu has its rows and no tapback strip; a double tap opens nothing; the reacted
    /// message shows no badge.
    @MainActor
    func testMessageMenuHasNoTapbackStrip() throws {
        for dark in [false, true] {
            let look = dark ? "dark" : "light"
            let app = launch(dark: dark)
            defer { app.terminate() }
            let row = app.cells[Self.reacted]
            try require(row.waitForExistence(timeout: 30), "\(look): the reacted message", app)
            reveal(row, in: app)
            step(app, "\(look)-1-transcript")
            checkNoReaction(on: row, look, app)

            // The hold: the menu, no strip.
            let bubble = try self.bubble(in: row, app)
            bubble.press(forDuration: 1.0)
            let reply = app.buttons["conversation.menu.arrowshape.turn.up.left"]
            try require(reply.waitForExistence(timeout: 5), "\(look): the hold opens the message's menu", app)
            pause(0.8)
            step(app, "\(look)-2-menu")
            try require(app.buttons["conversation.menu.doc.on.doc"].exists, "\(look): the menu keeps Copy", app)
            checkNoTapbackStrip(look, "after a hold", app)

            // Close it: a tap on the dim beside the menu, clear of the header and the lifted bubble.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.62)).tap()
            try require(gone(app.otherElements["conversation.actions"]), "\(look): the menu closes", app)
            pause(0.5)
            step(app, "\(look)-2b-menu-closed")
            pause(0.5)

            // The double tap: nothing opens. The row is found again (the menu's close can re-lay it out).
            reveal(row, in: app)
            try self.bubble(in: row, app).doubleTap()
            pause(1.2)
            step(app, "\(look)-3-double-tap")
            check(!app.otherElements["conversation.actions"].exists, "\(look): a double tap opens nothing")
            checkNoTapbackStrip(look, "after a double tap", app)
            if app.otherElements["conversation.actions"].exists {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.62)).tap()
                _ = gone(app.otherElements["conversation.actions"])
            }
        }
        XCTAssertEqual(misses, [], "every look shows no tapbacks")
    }

    /// The demo Chief hearts a "thanks!" I send: my bubble shows no badge and speaks no reaction.
    @MainActor
    func testChiefsTapbackOnMySendShowsNothing() throws {
        for dark in [false, true] {
            let look = dark ? "dark" : "light"
            let app = launch(dark: dark)
            defer { app.terminate() }
            let text = "thanks! \(look)"
            let field = app.textViews["conversation.composer.text"]
            field.tap()
            field.typeText(text)
            app.buttons["conversation.composer.send"].tap()
            // Chief's id replaces the local one once it has the message; its heart lands ~0.5 s after the read.
            let sent = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.message.msg_' AND label CONTAINS %@", text)).firstMatch
            try require(sent.waitForExistence(timeout: 20), "\(look): my message, acknowledged", app)
            let typing = Date().addingTimeInterval(6)
            while Date() < typing, !sent.label.contains("Read") { pause(0.2) }
            pause(3.0)
            step(app, "\(look)-4-after-chiefs-tapback")
            checkNoReaction(on: sent, look, app)
        }
        XCTAssertEqual(misses, [], "every look shows no tapbacks")
    }

    // MARK: Checks

    @MainActor
    private func check(_ ok: Bool, _ what: String) {
        guard !ok else { return }
        print("NOTAPBACKS-MISS \(what)")
        misses.append(what)
    }

    @MainActor
    private func checkNoTapbackStrip(_ look: String, _ when: String, _ app: XCUIApplication) {
        let tapbacks = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.tapback'"))
        check(tapbacks.count == 0, "\(look): no tapback strip \(when) (found \(tapbacks.count))")
        for name in ["Heart", "Thumbs up", "Thumbs down", "Ha ha!", "Exclamation mark", "Question mark"] {
            check(!app.buttons[name].exists, "\(look): no \(name) button \(when)")
        }
    }

    /// No Reactions element beside the row and nothing about a reaction in what it speaks.
    @MainActor
    private func checkNoReaction(on row: XCUIElement, _ look: String, _ app: XCUIApplication) {
        let label = row.label
        for word in ["loved", "liked", "disliked", "laughed", "emphasized", "questioned"] {
            check(!label.contains(word), "\(look): the row speaks no reaction (\(label))")
        }
        let reactions = row.descendants(matching: .any).matching(NSPredicate(format: "label == 'Reactions'"))
        check(reactions.count == 0, "\(look): no Reactions badge on the row")
    }

    // MARK: Steps

    @MainActor
    private func launch(dark: Bool) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        app.launch()
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func bubble(in row: XCUIElement, _ app: XCUIApplication) throws -> XCUIElement {
        let bubble = row.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.bubble.'")).firstMatch
        try require(bubble.waitForExistence(timeout: 10), "the row's bubble", app)
        return bubble
    }

    /// Scrolls until the row is on screen clear of the header and the composer.
    @MainActor
    private func reveal(_ cell: XCUIElement, in app: XCUIApplication) {
        let composer = app.textViews["conversation.composer.text"]
        for _ in 0..<12 {
            if cell.exists, cell.isHittable, cell.frame.maxY < composer.frame.minY - 8, cell.frame.minY > 160 { return }
            let transcript = app.collectionViews.firstMatch
            if !cell.exists || cell.frame.minY <= 160 {
                transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                    .press(forDuration: 0.01, thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
            } else {
                transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                    .press(forDuration: 0.01, thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)))
            }
            pause(0.6)
        }
    }

    @MainActor
    private func gone(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            pause(0.1)
        }
        return !element.exists
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func step(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "notapbacks~~\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func require(_ ok: Bool, _ what: String, _ app: XCUIApplication) throws {
        guard !ok else { return }
        step(app, "miss-\(what.prefix(60).replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: ":", with: ""))")
        print("NOTAPBACKS-TREE \(what)\n\(app.debugDescription)")
        throw Miss(what: what)
    }

    struct Miss: LocalizedError {
        var what: String
        var errorDescription: String? { "missing: \(what)" }
    }
}
