import XCTest

/// Large videos stream to the native player instead of arriving whole (Aziz, 2026-12-15: "videos
/// over a minimum length/size that are large to transport at once must be streamed ... bytes sent
/// as the user watches like YouTube, and the native player's buffered-progress bar shows bytes
/// arriving").
///
/// Every scene runs on the demo Mac (`-cmux-mobile-video-stream-demo`): a 40 s recording of about
/// 6 Mbit/s (about 30 MB; the HUD's `bytes=` says how many) and a 3 s clip, served over a 16 Mbit/s
/// link (`cmux-mobile-video-kbps`), faster than the video plays, as a home or office link is. A
/// whole read and a stream pay the same bytes per second. The HUD (`-cmux-mobile-video-hud`) says how each video
/// plays (`mode=stream|whole`) and how long from the tap to its first frame; each run prints
/// `VIDEOSTREAM <step> wall=<time>` lines and `VIDEOSTREAM-RESULT` lines the report reads.
///
/// - Chief, a received video: streamed (after) and read whole (before: the threshold set past the
///   file), the small clip read whole either way; the buffered bar growing; a seek to 75% plays at 0:30.
/// - Chief, a recording of the Mac's named in a message: streamed.
/// - Files and Links preview (AVKit's player): streamed and whole.
/// - Chief, a received video over a link with a one-second round trip per read (a relay): streamed.
/// - A link that drops mid-stream for 5 s: the video waits and goes on. One gone for good: it says
///   it can't play.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=VideoStreamingUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class VideoStreamingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .dark
    }

    /// Past every demo file: the whole-file path, as before streaming.
    static let wholeThreshold = ["-cmux-mobile-video-stream-min-bytes", "1000000000000"]

    // MARK: Chief

    @MainActor func testChiefLargeVideoStreams() throws { try chiefLarge(name: "chief-large-stream", extra: [], mode: "stream") }
    /// A relayed link (Aziz's iPhone, 2026-12-17): each read waits a second's round trip before its
    /// bytes come. One read at a time played an 8 Mbit/s video at about 1 Mbit/s; the read ahead
    /// keeps several in flight, so the stream still starts and plays through.
    @MainActor func testChiefLargeVideoStreamsOverASlowRoundTrip() throws {
        // A seek there plays as soon as its bytes come: the player's own wait for "enough" took 12 s.
        try chiefLarge(name: "chief-large-relay", extra: ["-cmux-mobile-video-rtt-ms", "1000"], mode: "stream",
                       seekWithinMs: 6000)
    }
    /// The same two links with AVFoundation's wait for "enough" before the first frame, the before
    /// of the fast start.
    @MainActor func testChiefLargeVideoStreamsWaitingToStart() throws {
        try chiefLarge(name: "chief-large-waits", extra: ["-cmux-mobile-video-fast-start", "0"], mode: "stream")
    }
    @MainActor func testChiefLargeVideoStreamsOverASlowRoundTripWaitingToStart() throws {
        try chiefLarge(name: "chief-large-relay-waits",
                       extra: ["-cmux-mobile-video-rtt-ms", "1000", "-cmux-mobile-video-fast-start", "0"], mode: "stream")
    }
    /// The same two links with no read ahead (one read at a time), the before of the read ahead.
    @MainActor func testChiefLargeVideoStreamsOneReadAtATime() throws {
        try chiefLarge(name: "chief-large-serial", extra: ["-cmux-mobile-video-read-ahead-bytes", "0"], mode: "stream")
    }
    @MainActor func testChiefLargeVideoStreamsOverASlowRoundTripOneReadAtATime() throws {
        try chiefLarge(name: "chief-large-relay-serial",
                       extra: ["-cmux-mobile-video-rtt-ms", "1000", "-cmux-mobile-video-read-ahead-bytes", "0"], mode: "stream")
    }
    @MainActor func testChiefLargeVideoBeforeReadsWhole() throws { try chiefLarge(name: "chief-large-whole", extra: Self.wholeThreshold, mode: "whole") }

    @MainActor
    func testChiefSmallVideoReadsWhole() throws {
        let app = launchChief([])
        defer { app.terminate() }
        let row = try videoRow(app, length: "0:03")
        step(app, "chief-small-0-bubble")
        tap(row)
        let hud = try playing(app, name: "chief-small", mode: "whole")
        pause(1.0)
        step(app, "chief-small-1-playing")
        result("chief-small", hud)
    }

    @MainActor
    func testChiefMacRecordingStreams() throws {
        let app = launchChief(["-cmux-mobile-chief-mac-video"])
        defer { app.terminate() }
        let row = try videoRow(app, length: "0:40", messageID: "msg_local_10")
        step(app, "chief-mac-0-bubble")
        tap(row)
        let hud = try playing(app, name: "chief-mac", mode: "stream")
        pause(2.0)
        step(app, "chief-mac-1-playing")
        result("chief-mac", hud)
    }

    @MainActor
    func testChiefStreamWaitsOutALinkDrop() throws {
        // The link drops once 6 MB went (during the first seconds of buffering) and comes back after 5 s.
        let app = launchChief(["-cmux-mobile-video-drop-at-bytes", "9000000", "-cmux-mobile-video-drop-seconds", "5"])
        defer { app.terminate() }
        let row = try videoRow(app, length: "0:40")
        tap(row)
        let hud = try playing(app, name: "chief-drop", mode: "stream")
        step(app, "chief-drop-0-playing")
        var sawWait = false
        for second in 1...30 {
            pause(1.0)
            let value = hud.value as? String ?? ""
            if value.contains("state=buffering") || value.contains("state=paused") { sawWait = true }
            if second % 3 == 0 { step(app, String(format: "chief-drop-1-t%02d", second)) }
        }
        let value = hud.value as? String ?? ""
        print("VIDEOSTREAM-RESULT chief-drop saw_wait=\(sawWait) final=\(value)")
        XCTAssertFalse(value.contains("failed"), "the stream went on after the link came back: \(value)")
    }

    /// The drops come 9 MB in: past the first frame's reads and the read ahead beside them (six
    /// 1 MiB chunks and the movie's index), so the video plays before its Mac goes.
    @MainActor
    func testChiefStreamGoneForGoodSaysSo() throws {
        let app = launchChief(["-cmux-mobile-video-drop-at-bytes", "9000000", "-cmux-mobile-video-drop-seconds", "0"])
        defer { app.terminate() }
        let row = try videoRow(app, length: "0:40")
        tap(row)
        _ = try playing(app, name: "chief-gone", mode: "stream")
        step(app, "chief-gone-0-playing")
        let alert = app.alerts["Can’t Play Video"]
        let shown = alert.waitForExistence(timeout: 60)
        step(app, "chief-gone-1-alert")
        print("VIDEOSTREAM-RESULT chief-gone alert=\(shown)")
        XCTAssertTrue(shown, "a stream whose Mac never comes back says it can't play\n\(app.debugDescription)")
    }

    // MARK: Files and Links preview

    @MainActor func testPreviewVideoStreams() throws { try preview(name: "preview-stream", extra: [], mode: "stream") }
    @MainActor func testPreviewVideoBeforeReadsWhole() throws { try preview(name: "preview-whole", extra: Self.wholeThreshold, mode: "whole") }

    // MARK: Flows

    @MainActor
    private func chiefLarge(name: String, extra: [String], mode: String, seekWithinMs: Int? = nil) throws {
        let app = launchChief(extra)
        defer { app.terminate() }
        let row = try videoRow(app, length: "0:40")
        step(app, "\(name)-0-bubble")
        tap(row)
        let hud = try playing(app, name: name, mode: mode)
        step(app, "\(name)-1-first-frame")
        // The controls with the buffered bar, twice: the arrived part grows as bytes come.
        // The track takes no touches, so it is never hittable: the slider over it says the
        // controls are up, and the track's value is read once they are.
        let buffered = app.descendants(matching: .any).matching(identifier: "conversation.video.buffered").firstMatch
        let slider = app.sliders["Playback Position"].firstMatch
        try require(showControls(app, slider) && buffered.exists, "the buffered bar", app)
        let early = buffered.value as? String ?? ""
        step(app, "\(name)-2-buffered-early")
        pause(4.0)
        _ = showControls(app, slider)
        let later = buffered.value as? String ?? ""
        step(app, "\(name)-3-buffered-later")
        print("VIDEOSTREAM-RESULT \(name)-buffered early=\(early) later=\(later)")
        // A seek to three quarters (0:30): the part there is read and plays.
        try require(showControls(app, slider), "the scrubber's slider", app)
        let seekStart = Date()
        slider.adjust(toNormalizedSliderPosition: 0.75)
        let play = app.buttons["conversation.video.playPause"]
        if play.label == "Play" { play.tap() }
        // Timed here, from the drag to the player moving on past 0:29 (the 40 s demo's three
        // quarters, less the slider's rounding).
        let arrived = waitFor(30) { Self.playingPast(29.0, hud) }
        let seekMs = Int(Date().timeIntervalSince(seekStart) * 1000)
        step(app, "\(name)-4-seeked")
        print("VIDEOSTREAM-RESULT \(name)-seek ms=\(arrived ? seekMs : -1) hud=\(hud.value as? String ?? "")")
        try require(arrived, "the video playing at 0:30 after the seek", app)
        if let seekWithinMs {
            try require(seekMs <= seekWithinMs, "a seek playing within \(seekWithinMs) ms (took \(seekMs) ms)", app)
        }
        result(name, hud)
    }

    @MainActor
    private func preview(name: String, extra: [String], mode: String) throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoEmbedded",
                                "-CmuxMobileTerminalDemoPhases", "filesopen", "-cmuxMobile.settings.appearance", "dark"]
            + Self.demoArguments + extra
        app.launch()
        defer { app.terminate() }
        let note = app.staticTexts["debug.terminal-demo"].firstMatch
        try require(waitFor(60) { note.exists && note.label == "files open" }, "the demo's Files and Links", app)
        let video = app.buttons.matching(NSPredicate(format: "label CONTAINS 'demo.mp4'")).firstMatch
        let text = app.staticTexts["demo.mp4"].firstMatch
        try require(waitFor(30) { video.exists || text.exists }, "the demo recording's row", app)
        step(app, "\(name)-0-list")
        // The thumbnail came from a stream too: only the recording's index and one frame were read.
        StreamingVideoMark.markTap()
        (video.exists ? video : text).tap()
        let hud = try playing(app, name: name, mode: mode)
        step(app, "\(name)-1-first-frame")
        pause(4.0)
        // AVKit's controls, its buffered bar among them.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        pause(0.6)
        step(app, "\(name)-2-controls")
        let slider = app.sliders.firstMatch
        if slider.waitForExistence(timeout: 3) {
            let seekStart = Date()
            slider.adjust(toNormalizedSliderPosition: 0.75)
            let arrived = waitFor(30) { Self.playingPast(29.0, hud) }
            step(app, "\(name)-3-seeked")
            print("VIDEOSTREAM-RESULT \(name)-seek ms=\(arrived ? Int(Date().timeIntervalSince(seekStart) * 1000) : -1)")
            try require(arrived, "the video playing at 0:30 after the seek", app)
        }
        result(name, hud)
    }

    // MARK: Helpers

    /// Whether the HUD says the player is playing at or past `seconds`.
    private static func playingPast(_ seconds: Double, _ hud: XCUIElement) -> Bool {
        let value = hud.value as? String ?? ""
        guard value.contains("state=playing"),
              let time = value.firstMatch(of: /time=([0-9.]+)/).flatMap({ Double($0.1) }) else { return false }
        return time >= seconds
    }

    /// Brings the viewer's controls up (a tap toggles them, and they may already show or have
    /// faded): true once `element` is on screen and can be touched.
    @MainActor
    private func showControls(_ app: XCUIApplication, _ element: XCUIElement) -> Bool {
        for _ in 0..<4 {
            if element.exists && element.isHittable { return true }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            pause(0.8)
        }
        return element.exists && element.isHittable
    }

    static let demoArguments = ["-cmux-mobile-video-stream-demo", "-cmux-mobile-video-hud", "-cmux-mobile-video-kbps", "16000"]

    @MainActor
    private func launchChief(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open",
                                "-cmuxMobile.settings.appearance", "dark"] + Self.demoArguments + extra
        app.launch()
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 90), "Chief's composer\n\(app.debugDescription)")
        return app
    }

    /// The transcript row of the video of `length` (its VoiceOver label: "Video, 0:40").
    @MainActor
    private func videoRow(_ app: XCUIApplication, length: String, messageID: String? = nil) throws -> XCUIElement {
        var format = "label CONTAINS %@"
        var args: [Any] = ["Video, \(length)"]
        if let messageID { format += " AND identifier == %@"; args.append("conversation.message.\(messageID)") }
        let row = app.cells.matching(NSPredicate(format: format, argumentArray: args)).firstMatch
        // The demo writes its 30 MB recording on the first launch: about a minute on a warm
        // simulator, over two on one made fresh for the run.
        try require(row.waitForExistence(timeout: 300), "the \(length) video's row", app)
        pause(1.0)
        return row
    }

    @MainActor
    private func tap(_ row: XCUIElement) {
        print("VIDEOSTREAM tap wall=\(Date().timeIntervalSince1970)")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)).tap()
    }

    /// Waits for the player's first frame (the HUD's `first_frame_ms`), checks how it played.
    @MainActor
    private func playing(_ app: XCUIApplication, name: String, mode: String) throws -> XCUIElement {
        let hud = app.descendants(matching: .any).matching(identifier: "video.hud").firstMatch
        let tapped = Date()
        try require(waitFor(180) {
            guard hud.exists, let value = hud.value as? String else { return false }
            return value.contains("first_frame_ms=") && !value.contains("first_frame_ms=-1")
        }, "\(name): the video's first frame", app)
        let value = hud.value as? String ?? ""
        print("VIDEOSTREAM-RESULT \(name)-first-frame wall_s=\(String(format: "%.2f", Date().timeIntervalSince(tapped))) hud=\(value)")
        XCTAssertTrue(value.contains("mode=\(mode)"), "\(name) plays as \(mode): \(value)")
        return hud
    }

    @MainActor
    private func result(_ name: String, _ hud: XCUIElement) {
        let value = hud.value as? String ?? ""
        print("VIDEOSTREAM-RESULT \(name)-end hud=\(value)")
        // The HUD's trace (each request, read and the first frame, in ms) for the report.
        let trace = XCTAttachment(string: value)
        trace.name = "videostream~~\(name)-trace"
        trace.lifetime = .keepAlways
        add(trace)
    }

    private func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return condition()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func step(_ app: XCUIApplication, _ name: String) {
        print("VIDEOSTREAM \(name) wall=\(Date().timeIntervalSince1970)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "videostream~~\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func require(_ ok: Bool, _ what: String, _ app: XCUIApplication) throws {
        guard !ok else { return }
        step(app, "miss-\(what.replacingOccurrences(of: " ", with: "-"))")
        print("VIDEOSTREAM-TREE \(what)\n\(app.debugDescription)")
        throw Miss(what: what)
    }

    struct Miss: LocalizedError {
        var what: String
        var errorDescription: String? { "missing: \(what)" }
    }
}

/// The tap's wall time in the run's log, for cutting the recording.
private enum StreamingVideoMark {
    static func markTap() { print("VIDEOSTREAM tap wall=\(Date().timeIntervalSince1970)") }
}
