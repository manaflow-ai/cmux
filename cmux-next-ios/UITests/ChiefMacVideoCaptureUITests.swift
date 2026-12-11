import XCTest

/// The pictures for Lawrence's 2026-12-05 ask ("like if the agent sends me a video") on the phone: Chief sends a
/// recording of the Mac's on a line of its own (`-cmux-mobile-chief-mac-video`, through the real ChiefWire, the
/// recording read as the link reads it). After: the words, then a video bubble with its first frame, a Play mark and its length;
/// a tap plays it full screen (the conversation's video player, as a video sent from the phone). Before (`-cmux-mobile-chief-mac-video-before`, the recording not read, as every
/// phone did): the path as a link. A capture only: `ChiefLocalVideoTests` checks the rule and the mapping.
final class ChiefMacVideoCaptureUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(dark: Bool, before: Bool) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmux-mobile-chief-mac-video", "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        if before { app.launchArguments.append("-cmux-mobile-chief-mac-video-before") }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        XCTAssertTrue(app.cells["conversation.message.msg_local_10"].waitForExistence(timeout: 30),
                      "Chief's recording message\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func keep(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testCaptureTheRecordingBefore() throws {
        for dark in [false, true] {
            let app = launch(dark: dark, before: true)
            keep(app, dark ? "chief-mac-video-before-dark" : "chief-mac-video-before-light")
            app.terminate()
        }
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testCaptureTheRecordingAfterAndPlayIt() throws {
        for dark in [false, true] {
            let app = launch(dark: dark, before: false)
            // The message reads its words, then "Video" and its length, as a video sent from the phone: the text
            // comes first, in the order Chief wrote it (Lawrence, 2026-12-07).
            let cell = app.cells.matching(NSPredicate(format: "identifier == 'conversation.message.msg_local_10' AND label CONTAINS 'Recorded it on the Mac:, Video, 0:03'")).firstMatch
            XCTAssertTrue(cell.waitForExistence(timeout: 30), "the video bubble, after its words\n\(app.debugDescription)")
            // The words' bubble is the row's top; the video tile follows it.
            let words = cell.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.bubble.'")).firstMatch
            XCTAssertTrue(words.waitForExistence(timeout: 10), "the words' bubble\n\(app.debugDescription)")
            XCTAssertLessThan(words.frame.minY - cell.frame.minY, cell.frame.height * 0.25, "the text sits above the video")
            keep(app, dark ? "chief-mac-video-after-dark" : "chief-mac-video-after-light")
            if !dark {
                // The video tile is the cell's lower part on the leading side, under the words.
                cell.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7)).tap()
                let player = app.descendants(matching: .any).matching(identifier: "conversation.video.player").firstMatch
                XCTAssertTrue(player.waitForExistence(timeout: 20), "the video player\n\(app.debugDescription)")
                keep(app, "chief-mac-video-playing-light")
            }
            app.terminate()
        }
        XCUIDevice.shared.appearance = .light
    }
}
