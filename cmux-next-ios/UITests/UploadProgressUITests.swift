import XCTest

/// Aziz, 2026-12-15: attachments in both composers show their upload as ChatGPT's iPhone composer
/// does. A thumbnail chip with a ring filling from the link's real progress, dimmed until it lands;
/// a tap on the ring stops it; a failure offers Retry; the ring settles to a check; Send waits for
/// every upload; several upload at once; nothing in the strip moves between phases.
///
/// Each test walks one case in the agent chat's composer or the terminal's, over the demo's
/// in-process link at a set rate (`ThrottledUploadLink`: the app's own `LinkUpload`, real byte
/// progress, no Mac), each upload held halfway until the test lets it land
/// (`CMUX_MOBILE_DEMO_UPLOAD_HOLD`), so the uploading phases are read while they surely run. Send is the
/// arrow in its disabled look meanwhile, no spinner (Aziz, 2026-12-15). Frames are attachments named `upload~~<case>~~<step>`; each case's start and
/// end are text attachments `uploadclip~~<case>~~start|end`, whose timestamps cut the run's video.
final class UploadProgressUITests: XCTestCase {
    enum Surface: String { case gui, terminal }
    enum Look: String {
        case light, dark
        var device: XCUIDevice.Appearance { self == .dark ? .dark : .light }
    }

    struct Case {
        var name: String
        var attach: String
        var bytes = 3 << 20
        var rate = String(512 << 10)
        var fail: String?
        /// Stop the first upload once it runs, then retry it.
        var cancelRetry = false
    }

    // Rates leave each upload on screen 6 s or more, so every phase is seen however long the launch takes.
    static let image = Case(name: "image", attach: "image", rate: String(192 << 10))
    static let video = Case(name: "video", attach: "video", rate: String(384 << 10))
    static let file = Case(name: "file", attach: "file", rate: String(384 << 10))
    static let cancelRetry = Case(name: "cancel-retry", attach: "file", rate: String(192 << 10), cancelRetry: true)
    static let failedRetry = Case(name: "failed-retry", attach: "file", rate: String(128 << 10), fail: "build-1")
    static let many = Case(name: "many", attach: "many", bytes: 3 << 19, rate: String(160 << 10))
    static let slow = Case(name: "slow-network", attach: "video", bytes: 1 << 20, rate: "slow")

    override func setUp() {
        continueAfterFailure = true
    }

    // The agent chat's composer.
    @MainActor func testGUIImageLight() throws { try run(.gui, Self.image, .light) }
    @MainActor func testGUIImageDark() throws { try run(.gui, Self.image, .dark) }
    @MainActor func testGUIVideoLight() throws { try run(.gui, Self.video, .light) }
    @MainActor func testGUIVideoDark() throws { try run(.gui, Self.video, .dark) }
    @MainActor func testGUIFileLight() throws { try run(.gui, Self.file, .light) }
    @MainActor func testGUIFileDark() throws { try run(.gui, Self.file, .dark) }
    @MainActor func testGUICancelRetryLight() throws { try run(.gui, Self.cancelRetry, .light) }
    @MainActor func testGUICancelRetryDark() throws { try run(.gui, Self.cancelRetry, .dark) }
    @MainActor func testGUIFailedRetryLight() throws { try run(.gui, Self.failedRetry, .light) }
    @MainActor func testGUIFailedRetryDark() throws { try run(.gui, Self.failedRetry, .dark) }
    @MainActor func testGUIManyLight() throws { try run(.gui, Self.many, .light) }
    @MainActor func testGUIManyDark() throws { try run(.gui, Self.many, .dark) }
    @MainActor func testGUISlowNetworkLight() throws { try run(.gui, Self.slow, .light) }
    @MainActor func testGUISlowNetworkDark() throws { try run(.gui, Self.slow, .dark) }

    // The terminal's composer.
    @MainActor func testTerminalImageLight() throws { try run(.terminal, Self.image, .light) }
    @MainActor func testTerminalImageDark() throws { try run(.terminal, Self.image, .dark) }
    @MainActor func testTerminalVideoLight() throws { try run(.terminal, Self.video, .light) }
    @MainActor func testTerminalVideoDark() throws { try run(.terminal, Self.video, .dark) }
    @MainActor func testTerminalFileLight() throws { try run(.terminal, Self.file, .light) }
    @MainActor func testTerminalFileDark() throws { try run(.terminal, Self.file, .dark) }
    @MainActor func testTerminalCancelRetryLight() throws { try run(.terminal, Self.cancelRetry, .light) }
    @MainActor func testTerminalCancelRetryDark() throws { try run(.terminal, Self.cancelRetry, .dark) }
    @MainActor func testTerminalFailedRetryLight() throws { try run(.terminal, Self.failedRetry, .light) }
    @MainActor func testTerminalFailedRetryDark() throws { try run(.terminal, Self.failedRetry, .dark) }
    @MainActor func testTerminalManyLight() throws { try run(.terminal, Self.many, .light) }
    @MainActor func testTerminalManyDark() throws { try run(.terminal, Self.many, .dark) }
    @MainActor func testTerminalSlowNetworkLight() throws { try run(.terminal, Self.slow, .light) }
    @MainActor func testTerminalSlowNetworkDark() throws { try run(.terminal, Self.slow, .dark) }

    // Reduce Motion: the same phases, cross-faded, the waiting ring still. Run these with the
    // simulator's Reduce Motion on (`cmux-next-ios-sim.sh test ... reducemotion=1`); the name only
    // keeps their frames apart.
    @MainActor func testGUIManyReduceMotionDark() throws { try run(.gui, Self.many, .dark, reduceMotion: true) }
    @MainActor func testTerminalManyReduceMotionLight() throws { try run(.terminal, Self.many, .light, reduceMotion: true) }

    @MainActor
    private func run(_ surface: Surface, _ item: Case, _ look: Look, reduceMotion: Bool = false) throws {
        let id = "\(surface.rawValue)-\(item.name)-\(look.rawValue)\(reduceMotion ? "-reducemotion" : "")"
        XCUIDevice.shared.appearance = look.device
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_ATTACH"] = item.attach
        app.launchEnvironment["CMUX_MOBILE_DEMO_ATTACH_BYTES"] = String(item.bytes)
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPLOAD_BPS"] = item.rate
        app.launchEnvironment["CMUX_MOBILE_DEMO_ATTACH_TEXT"] = surface == .gui ? "Here is what I see" : "cat"
        if let fail = item.fail { app.launchEnvironment["CMUX_MOBILE_DEMO_UPLOAD_FAIL"] = fail }
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPLOAD_HOLD"] = "1"
        if surface == .terminal { app.launchEnvironment["CMUX_MOBILE_DEMO_COMPOSER"] = "uploads" }
        // The terminal page takes its Mac's theme's look, not the phone's: light is a light theme.
        if surface == .terminal && look == .light { app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_THEME"] = "light" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", surface == .gui ? "disclosure-chat" : "ws-terminal-composer"]
        app.launch()
        defer { app.terminate() }
        mark(id, "start")
        defer { mark(id, "end") }

        let send = app.buttons[surface == .gui ? "agentChat.composer.send" : "terminal.composer.send"]
        let thumbs = app.descendants(matching: .any).matching(identifier: surface == .gui ? "attachment.thumb" : "terminal.attachment")
        // Each chip is one element whose value is its upload's phase; Cancel and Retry are the ring
        // drawn on it (and its VoiceOver actions).
        let uploading = thumbs.matching(NSPredicate(format: "value BEGINSWITH 'Uploading' OR value BEGINSWITH 'Waiting'"))
        let stopped = thumbs.matching(NSPredicate(format: "value BEGINSWITH 'Upload failed' OR value == 'Upload cancelled'"))
        let cancel = uploading
        let retry = stopped
        // The composer's own chips have a remove badge; the sent message's thumbnails do not.
        let removeBadges = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove'"))
        XCTAssertTrue(thumbs.firstMatch.waitForExistence(timeout: 40), "\(id): the attachments\n\(app.debugDescription)")
        XCTAssertTrue(send.waitForExistence(timeout: 10), "\(id): the send button")

        let uploads = !(surface == .gui && item.attach == "image")
        if uploads {
            XCTAssertTrue(cancel.firstMatch.waitForExistence(timeout: 10), "\(id): the ring shows while it uploads")
            Thread.sleep(forTimeInterval: 0.6)
            shot(app, id, "1-uploading")
            // One read: the button is Send, off, saying why it waits (no progress label of its own).
            let now = try send.snapshot()
            XCTAssertFalse(now.isEnabled, "\(id): Send waits for the uploads")
            XCTAssertEqual(now.label, "Send", "\(id): the button stays Send while it waits")
            XCTAssertEqual(now.value as? String, "Waiting for attachments to upload", "\(id): it says why it waits")
            let strip = thumbs.firstMatch.frame
            Thread.sleep(forTimeInterval: 1.2)
            shot(app, id, "2-uploading-later")
            XCTAssertEqual(thumbs.firstMatch.frame.minX, strip.minX, accuracy: 0.5, "\(id): the chip does not move while it uploads")
            XCTAssertEqual(thumbs.firstMatch.frame.size.height, strip.size.height, accuracy: 0.5, "\(id): nor change its height")
        }
        if item.cancelRetry {
            tapRing(cancel.firstMatch)
            XCTAssertTrue(retry.firstMatch.waitForExistence(timeout: 5), "\(id): a cancelled upload offers Retry")
            Thread.sleep(forTimeInterval: 0.5)
            shot(app, id, "3-cancelled")
            XCTAssertFalse(send.isEnabled, "\(id): a cancelled attachment holds Send")
            tapRing(retry.firstMatch)
            XCTAssertTrue(cancel.firstMatch.waitForExistence(timeout: 5), "\(id): Retry uploads it again")
            Thread.sleep(forTimeInterval: 0.8)
            shot(app, id, "4-retrying")
        }
        if item.fail != nil {
            // It retries by itself first, out of sight for the 10 s quiet bound; the demo "Mac" keeps
            // refusing it that long, so the chip then says it failed.
            XCTAssertTrue(retry.firstMatch.waitForExistence(timeout: 60), "\(id): a failed upload offers Retry")
            Thread.sleep(forTimeInterval: 0.6)
            shot(app, id, "3-failed")
            XCTAssertFalse(send.isEnabled, "\(id): a failed attachment holds Send")
            tapRing(retry.firstMatch)
            XCTAssertTrue(cancel.firstMatch.waitForExistence(timeout: 5), "\(id): Retry uploads it again")
            Thread.sleep(forTimeInterval: 0.8)
            shot(app, id, "4-retrying")
        }
        // Every upload lands: the check settles, the chip clears, Send lights up.
        TerminalSendPlainFillUITests.releaseUploads()
        let ready = NSPredicate(format: "isEnabled == true")
        expectation(for: ready, evaluatedWith: send)
        waitForExpectations(timeout: 90)
        Thread.sleep(forTimeInterval: 0.1)
        shot(app, id, "5-settling")
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertFalse(cancel.firstMatch.exists || stopped.firstMatch.exists, "\(id): no ring once every upload landed")
        shot(app, id, "6-done")
        send.tap()
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, id, "7-sent")
        XCTAssertEqual(removeBadges.count, 0, "\(id): the attachments went with the message")
    }

    /// Taps the ring where it is drawn: the middle of a 56 pt thumbnail, or a file chip's icon.
    @MainActor
    private func tapRing(_ chip: XCUIElement) {
        let frame = chip.frame
        let x = frame.width <= 60 ? frame.width / 2 : 28
        chip.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: frame.height / 2)).tap()
    }

    /// A text attachment whose timestamp marks where the case starts or ends in the run's video.
    @MainActor
    private func mark(_ id: String, _ edge: String) {
        let attachment = XCTAttachment(string: "\(id) \(edge) \(Date().timeIntervalSince1970)")
        attachment.name = "uploadclip~~\(id)~~\(edge)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ id: String, _ step: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "upload~~\(id)~~\(step)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
