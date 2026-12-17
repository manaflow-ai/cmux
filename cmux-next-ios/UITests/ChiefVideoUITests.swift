import XCTest

/// Videos in Chief's Photos (Aziz, 2026-12-06: "i want to also be able to select videos in the photos
/// selection of Chief on the iOS app. rn it only lets me attach photos").
///
/// The `chief-videos` demo opens the demo Chief and saves two sample videos to the simulator's library
/// once, after the Photos access alert each run answers: CMUX-SCENES.mov (0:06, portrait, small; each
/// second a color and a count of dots) and CMUX-GRAIN.mov (0:08, 1080p, a large file). A picked video
/// shows its length on its card and prepares under a progress ring with Send held, then goes with its
/// poster; the demo Chief answers with what arrived (name, length, size, poster) and the sent bubble
/// plays it. `-cmux-mobile-video-limit-bytes` lowers the 100 MB limit in a DEBUG build, so the 720p
/// copy and the refusal show with short samples. Every step prints `CHIEFVIDEO <step> wall=<time>` to
/// cut the run's recording.
final class ChiefVideoUITests: XCTestCase {
    typealias C = UIStateCaptureCase
    typealias Look = UIStateCaptureCase.Look

    static let scenes = "Video, 0:06"
    static let grain = "Video, 0:08"

    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: Flows

    /// One video picked in the drawer, sent, answered and played, in light and dark.
    @MainActor
    func testDrawerVideoSendsAndPlays() throws {
        for look in Look.allCases {
            let name = "drawer-\(look.rawValue)"
            let app = launch(look)
            try allowPhotos(app, full: true, name)
            try openDrawer(app, name)
            let cell = try gridCell(app, Self.scenes, name)
            step(app, "\(name)-1-drawer")
            cell.tap()
            step(app, "\(name)-2-picked")
            try card(app, Self.scenes, name)
            step(app, "\(name)-3-card")
            try closeDrawer(app, name)
            try send(app, name)
            try bubble(app, Self.scenes, name)
            try reply(app, "Got the video.", name)
            try reply(app, "CMUX-SCENES.mov: 0:06, 1080×1920", name)
            try reply(app, "poster frame included", name)
            step(app, "\(name)-4-answered")
            try play(app, Self.scenes, name)
            app.terminate()
        }
    }

    /// A video and a photo in one message: both cards, both in the bubble, the answer names both.
    @MainActor
    func testVideoWithAPhoto() throws {
        let name = "video-and-photo"
        let app = launch(.light)
        try allowPhotos(app, full: true, name)
        try openDrawer(app, name)
        try gridCell(app, Self.scenes, name).tap()
        let photo = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.photo.' AND NOT (label BEGINSWITH 'Video')")).firstMatch
        try require(photo.waitForExistence(timeout: 20), "a photo in the drawer", app)
        photo.tap()
        try card(app, Self.scenes, name)
        let cards = app.descendants(matching: .any).matching(identifier: "conversation.composer.attachment")
        try require(wait(cards, count: 2, timeout: 20), "two cards on the composer (\(cards.count))", app)
        step(app, "\(name)-1-cards")
        try closeDrawer(app, name)
        try send(app, name)
        try reply(app, "Got the video and the photo.", name)
        step(app, "\(name)-2-answered")
        app.terminate()
    }

    /// The drawer dragged up to the system picker (its "Photos" and "Collections"): a video picked
    /// there joins the composer the same way.
    @MainActor
    func testFullPickerVideo() throws {
        let name = "full-picker"
        let app = launch(.dark)
        try allowPhotos(app, full: true, name)
        try openDrawer(app, name)
        _ = try gridCell(app, Self.scenes, name)
        let drawer = C.any(app, "conversation.photoDrawer")
        drawer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.005))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)))
        let chrome = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Collections' OR label BEGINSWITH 'Select up to'")).firstMatch
        try require(chrome.waitForExistence(timeout: 15), "the system picker at the large detent", app)
        C.pause(1.5)
        step(app, "\(name)-1-picker")
        // One of the picker's own items (Photos labels each "Video, six seconds, <date>"), never its
        // grid group, whose label starts with the first item's and whose middle is a photo.
        let video = pickerVideo(app, seconds: "six")
        try require(video.waitForExistence(timeout: 15), "the 0:06 video in the system picker", app)
        video.tap()
        step(app, "\(name)-2-picked")
        // The picker hands each pick over as it is made: the composer under it has the card.
        try card(app, Self.scenes, name)
        step(app, "\(name)-3-card")
        try closeDrawer(app, name)
        try send(app, name)
        try reply(app, "Got the video.", name)
        step(app, "\(name)-4-answered")
        app.terminate()
    }

    /// The system picker's confirm (its checkmark, top right) closes the drawer and keeps what was
    /// picked on the composer (T103: the checkmark highlighted and the picker stayed; only a drag down
    /// closed it). A photo is picked and confirmed at once, before it has loaded: it still arrives.
    @MainActor
    func testFullPickerConfirmClosesDrawer() throws {
        for look in Look.allCases {
            let name = "confirm-\(look.rawValue)"
            let app = launch(look)
            try allowPhotos(app, full: true, name)
            try openDrawer(app, name)
            _ = try gridCell(app, Self.scenes, name)
            try openFullPicker(app, name)
            let video = pickerVideo(app, seconds: "six")
            try require(video.waitForExistence(timeout: 15), "the 0:06 video in the system picker", app)
            video.tap()
            try card(app, Self.scenes, name)
            let photo = app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier == 'PXGGridLayout-Info' AND label BEGINSWITH 'Photo'"
            )).firstMatch
            try require(photo.waitForExistence(timeout: 15), "a photo in the system picker", app)
            photo.tap()
            step(app, "\(name)-2-picked")
            let confirm = pickerConfirm(app)
            try require(confirm.waitForExistence(timeout: 10), "the system picker's confirm button", app)
            confirm.tap()
            print("CHIEFVIDEO \(name)-confirmed wall=\(Date().timeIntervalSince1970)")
            let drawer = C.any(app, "conversation.photoDrawer")
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: drawer)
            let closed = XCTWaiter().wait(for: [gone], timeout: 5) == .completed
            step(app, "\(name)-3-after-confirm")
            try require(closed, "the drawer closed by the picker's confirm", app)
            let cards = app.descendants(matching: .any).matching(identifier: "conversation.composer.attachment")
            try require(wait(cards, count: 2, timeout: 20), "the video and the photo on the composer (\(cards.count))", app)
            step(app, "\(name)-4-cards")
            try send(app, name)
            try reply(app, "Got the video and the photo.", name)
            step(app, "\(name)-5-answered")
            app.terminate()
        }
    }

    /// A file over the limit is made again at 720p (sent as MP4); one still over it is refused with an
    /// alert that says why, and nothing is sent. The limit here is lowered to the bytes the launch
    /// argument names (a DEBUG build only).
    @MainActor
    func testOverTheLimitIsMadeSmallerOrRefused() throws {
        // 100 KB: even the 720p copy of the 8 s sample is over it.
        let name = "too-large"
        let app = launch(.light, limitBytes: 100_000)
        try allowPhotos(app, full: true, name)
        try openDrawer(app, name)
        try gridCell(app, Self.grain, name).tap()
        step(app, "\(name)-1-preparing")
        let alert = app.alerts["Video Too Large"]
        try require(alert.waitForExistence(timeout: 90), "the Video Too Large alert", app)
        // The alert names the limit in force (the lowered 100 KB here, 100 MB in the app).
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS '100 KB'")).firstMatch.exists)
        step(app, "\(name)-2-refused")
        alert.buttons["OK"].tap()
        let cards = app.descendants(matching: .any).matching(identifier: "conversation.composer.attachment")
        try require(wait(cards, count: 0, timeout: 10), "the refused card gone (\(cards.count))", app)
        step(app, "\(name)-3-no-card")
        app.terminate()

        // 12 MB: the 8 s 1080p sample is over it, its 720p copy is not.
        let smaller = "made-smaller"
        let again = launch(.dark, limitBytes: 12_000_000)
        try allowPhotos(again, full: true, smaller)
        try openDrawer(again, smaller)
        try gridCell(again, Self.grain, smaller).tap()
        step(again, "\(smaller)-1-preparing")
        try card(again, Self.grain, smaller, timeout: 120)
        try closeDrawer(again, smaller)
        try send(again, smaller)
        try reply(again, "CMUX-GRAIN.mp4: 0:08, 1280×720", smaller)
        step(again, "\(smaller)-2-answered")
        again.terminate()
    }

    /// Limited access: the person shares the 0:06 sample in the system's picker; the drawer shows only
    /// what the app may see (that video and the samples the app saved itself), and a video from it
    /// sends the same way.
    @MainActor
    func testLimitedAccess() throws {
        let name = "limited"
        let app = launch(.light)
        try allowPhotos(app, full: false, name)
        try openDrawer(app, name)
        try gridCell(app, Self.scenes, name).tap()
        try card(app, Self.scenes, name)
        step(app, "\(name)-1-card")
        try closeDrawer(app, name)
        try send(app, name)
        try reply(app, "Got the video.", name)
        step(app, "\(name)-2-answered")
        app.terminate()
    }

    // MARK: Steps

    @MainActor
    private func launch(_ look: Look, limitBytes: Int? = nil) -> XCUIApplication {
        XCUIDevice.shared.appearance = look.device
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        // Each run answers the access alert itself (Full or Limited).
        app.resetAuthorizationStatus(for: .photos)
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", "chief-videos"]
        if let limitBytes { app.launchArguments += ["-cmux-mobile-video-limit-bytes", "\(limitBytes)"] }
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        return app
    }

    /// Answers the Photos access alert the demo's seeding raises: Allow Full Access, or limited access
    /// with the 0:06 sample picked in the system's list of what to share (iOS 27 names the choice
    /// "Select Photos", earlier versions "Limit Access"; the TCC identifiers are the same).
    @MainActor
    private func allowPhotos(_ app: XCUIApplication, full: Bool, _ name: String) throws {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let choice = NSPredicate(format: full
            ? "identifier == 'kTCCServicePhotos-allow-button' OR label BEGINSWITH 'Allow Full Access'"
            : "identifier == 'kTCCServicePhotos-limited-button' OR label BEGINSWITH 'Limit Access' OR label == 'Select Photos'")
        let button = springboard.alerts.buttons.matching(choice).firstMatch
        try require(button.waitForExistence(timeout: 30), "the Photos access alert's \(full ? "Allow Full Access" : "Select Photos")", springboard)
        step(app, "\(name)-0-access-alert")
        button.tap()
        // Full access: later iOS versions confirm it in a second alert.
        // Limited: the system's picker of what to share; the sample video is picked, then Done.
        var picked = false
        for _ in 0..<6 {
            C.pause(1.5)
            let again = springboard.alerts.buttons.matching(choice).firstMatch
            if again.exists { again.tap(); continue }
            guard !full else { break }
            if !picked {
                for owner in [app, springboard] {
                    let video = pickerVideo(owner, seconds: "six")
                    if video.exists, video.isHittable {
                        video.tap()
                        picked = true
                        C.pause(1)
                        step(app, "\(name)-0b-share-picker")
                        break
                    }
                }
            }
            var tapped = false
            for owner in [app, springboard] {
                let done = owner.buttons.matching(NSPredicate(
                    format: "label IN {'Done', 'Continue'} OR label BEGINSWITH 'Allow Access'"
                )).firstMatch
                if done.exists, done.isHittable {
                    done.tap()
                    tapped = true
                    break
                }
            }
            if !tapped, picked { break }
        }
        print("CHIEFVIDEO \(name)-access \(full ? "full" : "limited") wall=\(Date().timeIntervalSince1970)")
    }

    /// A video item of the system photo picker: Photos labels each "Video, six seconds, <date>".
    @MainActor
    private func pickerVideo(_ owner: XCUIApplication, seconds: String) -> XCUIElement {
        owner.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'PXGGridLayout-Info' AND label BEGINSWITH %@", "Video, \(seconds) seconds"
        )).firstMatch
    }

    @MainActor
    private func openDrawer(_ app: XCUIApplication, _ name: String) throws {
        let plus = app.buttons["conversation.composer.plus"]
        try require(plus.waitForExistence(timeout: 30), "the Chief composer's +", app)
        try require(C.tap(plus, "+") == nil, "+ tapped", app)
        try require(C.tap(C.any(app, "conversation.apps.photo.on.rectangle"), "Photos") == nil, "the apps menu's Photos", app)
        try require(C.any(app, "conversation.photoDrawer").waitForExistence(timeout: 15), "the Photos drawer", app)
    }

    /// Drags the drawer up by its grabber to the large detent, where the system picker shows.
    @MainActor
    private func openFullPicker(_ app: XCUIApplication, _ name: String) throws {
        let drawer = C.any(app, "conversation.photoDrawer")
        drawer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.005))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)))
        let chrome = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Collections' OR label BEGINSWITH 'Select up to'")).firstMatch
        try require(chrome.waitForExistence(timeout: 15), "the system picker at the large detent", app)
        C.pause(1.5)
        step(app, "\(name)-1-picker")
    }

    /// The system picker's confirm: the checkmark at the top right of its bar ("Add" or "Done").
    @MainActor
    private func pickerConfirm(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "label IN {'Add', 'Done', 'Confirm', 'checkmark'} OR identifier IN {'Add', 'Done', 'checkmark'}"
        )).firstMatch
    }

    /// The drawer's cell for a video of that length, once the demo's samples are in the library.
    @MainActor
    private func gridCell(_ app: XCUIApplication, _ label: String, _ name: String) throws -> XCUIElement {
        let cell = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.photo.' AND label == %@", label)).firstMatch
        try require(cell.waitForExistence(timeout: 90), "a drawer cell labeled \(label)", app)
        return cell
    }

    /// The composer's card reads "Preparing video" while the video is made ready, then its length.
    @MainActor
    private func card(_ app: XCUIApplication, _ label: String?, _ name: String, timeout: TimeInterval = 60) throws {
        let ready = label.map { NSPredicate(format: "label == %@", $0) } ?? NSPredicate(format: "label BEGINSWITH 'Video, '")
        let card = app.descendants(matching: .any).matching(identifier: "conversation.composer.attachment").matching(ready).firstMatch
        try require(card.waitForExistence(timeout: timeout), "the composer card \(label ?? "Video, …")", app)
    }

    /// Drags the drawer down by its grabber; from the picker's height it can take a second drag (the
    /// sheet stops at the drawer's height first).
    @MainActor
    private func closeDrawer(_ app: XCUIApplication, _ name: String) throws {
        let drawer = C.any(app, "conversation.photoDrawer")
        for _ in 0..<3 where drawer.exists {
            drawer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01))
                .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: drawer)
            if XCTWaiter().wait(for: [gone], timeout: 4) == .completed { return }
        }
        try require(!drawer.exists, "the drawer closed", app)
    }

    @MainActor
    private func send(_ app: XCUIApplication, _ name: String) throws {
        let send = app.buttons["conversation.composer.send"]
        try require(send.waitForExistence(timeout: 15), "Send", app)
        send.tap()
        print("CHIEFVIDEO \(name)-sent wall=\(Date().timeIntervalSince1970)")
    }

    @MainActor
    private func bubble(_ app: XCUIApplication, _ label: String, _ name: String) throws {
        let bubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.bubble.' AND label CONTAINS %@", label)).firstMatch
        try require(bubble.waitForExistence(timeout: 30), "a sent bubble with \(label)", app)
    }

    @MainActor
    private func reply(_ app: XCUIApplication, _ text: String, _ name: String) throws {
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        try require(reply.waitForExistence(timeout: 45), "Chief's answer with \"\(text)\"", app)
    }

    /// The bubble plays the video full screen (it opens out of its bubble into the viewer); closed again after a few seconds.
    @MainActor
    private func play(_ app: XCUIApplication, _ label: String, _ name: String) throws {
        let bubble = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.bubble.' AND label CONTAINS %@", label)).firstMatch
        try require(C.tap(bubble, "the video bubble") == nil, "the video bubble tapped", app)
        let player = C.any(app, "conversation.video.player")
        try require(player.waitForExistence(timeout: 20), "the video player", app)
        C.pause(3)
        step(app, "\(name)-5-playing")
        let close = app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Done'}")).firstMatch
        if close.waitForExistence(timeout: 3) {
            close.tap()
        } else {
            app.swipeDown(velocity: .fast)
        }
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: player)
        _ = XCTWaiter().wait(for: [gone], timeout: 10)
        step(app, "\(name)-6-closed")
    }

    // MARK: Helpers

    /// A screenshot named for the step, and its wall clock for the recording.
    @MainActor
    private func step(_ app: XCUIApplication, _ name: String) {
        print("CHIEFVIDEO \(name) wall=\(Date().timeIntervalSince1970)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "chiefvideo~~\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func require(_ ok: Bool, _ what: String, _ app: XCUIApplication) throws {
        guard !ok else { return }
        step(app, "miss-\(what.replacingOccurrences(of: " ", with: "-"))")
        print("CHIEFVIDEO-TREE \(what)\n\(app.debugDescription)")
        throw Miss(what: what)
    }

    /// A step that did not happen; thrown, so the test stops there and says which.
    struct Miss: LocalizedError {
        var what: String
        var errorDescription: String? { "missing: \(what)" }
    }

    @MainActor
    private func wait(_ query: XCUIElementQuery, count: Int, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == %d", count), object: query)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}
