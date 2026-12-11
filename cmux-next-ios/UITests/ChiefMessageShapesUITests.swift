import XCTest

/// I27, Aziz's two Chief chat reports of 2026-12-02 on the TestFlight build:
/// - "chief chat messages aren't loading": a photo he sent drew as a tall empty gray balloon. The Cloud
///   backend never downloaded a photo's bytes; it does now, and a photo whose bytes never come shows a
///   photo glyph instead of a blank balloon.
/// - "replying to a certain iMessage row doesn't work, it refuses to swipe right": a Chief note threaded
///   under a message the phone never loaded committed the swipe and then opened nothing.
/// The mock Chief's `-cmux-mobile-chief-shapes` scene (through the real ChiefWire) holds every message kind
/// of both reports after the seeded history: msg_local_9 Chief's long status, 10 my photo, 11 my x.com
/// link with a question, 12 Chief's "Still can't answer" threaded under a message not loaded, 13 my
/// question, 14 Chief's note replying to it, 15 Chief's table, 16 my unsent message.
final class ChiefMessageShapesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    private func launch(dark: Bool, photoBytes: Bool) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmux-mobile-chief-shapes", "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        if !photoBytes { app.launchArguments.append("-cmux-mobile-chief-shapes-nobytes") }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        XCTAssertTrue(app.cells["conversation.message.msg_local_15"].waitForExistence(timeout: 15), "the shapes scene\n\(app.debugDescription)")
        return app
    }

    /// Every kind, light and dark, with the photo's bytes (what the Cloud backend now delivers) and
    /// without (what it delivered before the fix, and a photo whose download fails). A capture: the
    /// Cloud download itself is ChiefCloudPhotoTests' (kit).
    @MainActor
    func testCaptureEveryMessageKind() throws {
        for photoBytes in [true, false] {
            for dark in [false, true] {
                let app = launch(dark: dark, photoBytes: photoBytes)
                let name = "shapes-\(photoBytes ? "bytes" : "nobytes")-\(dark ? "dark" : "light")"
                attach(app, "\(name)-bottom")
                let photoRow = app.cells["conversation.message.msg_local_10"]
                reveal(photoRow, in: app)
                attach(app, "\(name)-photo")
                app.terminate()
            }
        }
    }

    /// A right swipe on each message row opens its reply thread, the row Chief threaded under a
    /// message this phone never loaded included.
    @MainActor
    func testEveryMessageRowTakesASwipeToReply() throws {
        let app = launch(dark: false, photoBytes: true)
        let rows: [(id: Int, outgoing: Bool, what: String)] = [
            (15, false, "Chief's table"),
            (14, false, "Chief's note replying to my loaded question"),
            (13, true, "my question"),
            (12, false, "Chief's note threaded under a message not loaded"),
            (11, true, "my link with a question"),
            (10, true, "my photo"),
            (9, false, "Chief's long status"),
        ]
        let thread = app.otherElements["conversation.replyThread"]
        for row in rows {
            let cell = app.cells["conversation.message.msg_local_\(row.id)"]
            reveal(cell, in: app)
            let start = cell.coordinate(withNormalizedOffset: CGVector(dx: row.outgoing ? 0.72 : 0.3, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 150, dy: 0)),
                        withVelocity: .default, thenHoldForDuration: 0.1)
            let opened = thread.waitForExistence(timeout: 4)
            attach(app, "swipe-msg_local_\(row.id)")
            XCTAssertTrue(opened, "a right swipe on \(row.what) (msg_local_\(row.id)) opens its reply thread\n\(app.debugDescription)")
            XCTAssertEqual(app.buttons["conversation.header.trailing"].label, "Close", "reply mode for \(row.what)")
            app.buttons["conversation.header.trailing"].tap()
            let closed = NSPredicate(format: "exists == false")
            expectation(for: closed, evaluatedWith: thread)
            waitForExpectations(timeout: 5)
        }
    }

    /// Scrolls the transcript until `cell` is fully on screen above the composer.
    @MainActor
    private func reveal(_ cell: XCUIElement, in app: XCUIApplication) {
        let composer = app.textViews["conversation.composer.text"]
        for _ in 0..<12 {
            if cell.exists, cell.isHittable, cell.frame.maxY < composer.frame.minY - 8, cell.frame.minY > 120 { return }
            let transcript = app.collectionViews.firstMatch
            if !cell.exists || cell.frame.minY <= 120 {
                transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
                    .press(forDuration: 0.01, thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
            } else {
                transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                    .press(forDuration: 0.01, thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)))
            }
        }
        XCTAssertTrue(cell.exists && cell.isHittable, "\(cell.identifier) on screen\n\(app.debugDescription)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
