import XCTest

/// Photos and videos open out of their bubble and go back into it as in Messages, a video's bubble
/// shows Messages' play button, and a tile whose picture is not there yet shows a loading band
/// (Aziz, 2026-12-12: "make it so that the transition for leaving and entering a video / image
/// matches imessage perfectly and that the way the video is previewed is the same with the play
/// button and all"; and a sweeping-gradient loading state for pictures and videos).
///
/// The demo Chief's history carries a photo I sent (`-cmux-mobile-chief-shapes`, msg_local_10) and a
/// recording Chief sent (`-cmux-mobile-chief-mac-video`, msg_local_10 of that scene). Every step
/// prints `CHIEFMEDIA <step> wall=<time>` to cut the run's recording; the spring, the fades and the
/// play button's size are CmuxConversationGeometry's unit tests against the measured frames.
final class ChiefMediaOpenUITests: XCTestCase {
    private enum Scene {
        case photo, video

        var argument: String { self == .photo ? "-cmux-mobile-chief-shapes" : "-cmux-mobile-chief-mac-video" }
        var lastRow: String { self == .photo ? "conversation.message.msg_local_15" : "conversation.message.msg_local_10" }
    }

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    // MARK: Flows

    /// A photo: tap opens it full screen, Close flies it back; a short drag lets go and it stays;
    /// a longer drag closes it. The bubble is where it was after each.
    @MainActor
    func testPhotoOpensAndClosesIntoItsBubble() throws {
        for dark in [false, true] {
            let name = "photo-\(dark ? "dark" : "light")"
            let app = launch(.photo, dark: dark)
            let row = app.cells["conversation.message.msg_local_10"]
            reveal(row, in: app)
            let bubble = try self.bubble(in: row, app)
            let resting = bubble.frame
            step(app, "\(name)-0-bubble")
            let viewer = app.descendants(matching: .any).matching(identifier: "conversation.photoViewer").firstMatch

            step(app, "\(name)-1-open")
            bubble.tap()
            try require(viewer.waitForExistence(timeout: 10), "the photo viewer", app)
            pause(1.0)
            step(app, "\(name)-2-opened")
            try closeByButton(app, viewer, name: "\(name)-3-close")
            XCTAssertEqual(bubble.frame.midY, resting.midY, accuracy: 1, "the bubble is where it was after Close")

            bubble.tap()
            try require(viewer.waitForExistence(timeout: 10), "the photo viewer, again", app)
            pause(1.0)
            step(app, "\(name)-4-drag-cancel")
            drag(app, by: 50, hold: 0.4)
            pause(0.8)
            try require(viewer.exists, "the viewer after a short drag", app)
            step(app, "\(name)-5-drag-commit")
            drag(app, by: 230, hold: 0)
            try require(gone(viewer), "the viewer closed by the drag", app)
            pause(0.8)
            step(app, "\(name)-6-closed")
            XCTAssertEqual(bubble.frame.midY, resting.midY, accuracy: 1, "the bubble is where it was after the drag")
            app.terminate()
        }
    }

    /// A video: tap flies its poster out of the bubble and it plays; a tap shows the controls
    /// (Pause, the skips, the scrubber); Close and a drag fly it back to the bubble's play button.
    @MainActor
    func testVideoOpensPlaysAndClosesIntoItsBubble() throws {
        for dark in [false, true] {
            let name = "video-\(dark ? "dark" : "light")"
            let app = launch(.video, dark: dark)
            // The row reads its video's length to VoiceOver (the bubble no longer draws it): launch waited for it.
            let row = app.cells["conversation.message.msg_local_10"]
            let resting = row.frame
            // The poster is there (the play button draws over it).
            pause(1.5)
            step(app, "\(name)-0-bubble")
            let tile = row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7))
            let player = app.descendants(matching: .any).matching(identifier: "conversation.video.player").firstMatch
            let viewer = app.descendants(matching: .any).matching(identifier: "conversation.photoViewer").firstMatch

            step(app, "\(name)-1-open")
            tile.tap()
            try require(player.waitForExistence(timeout: 20), "the video in the viewer", app)
            try require(viewer.exists, "the viewer the video opened in (not the system player)", app)
            pause(1.2)
            step(app, "\(name)-2-playing")
            // The controls come with a tap.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
            let playPause = app.buttons["conversation.video.playPause"]
            try require(playPause.waitForExistence(timeout: 5), "the play/pause button", app)
            try require(app.buttons["conversation.video.skipBack"].exists && app.buttons["conversation.video.skipForward"].exists, "the skip buttons", app)
            try require(app.descendants(matching: .any).matching(identifier: "conversation.video.scrubber").firstMatch.exists, "the scrubber", app)
            pause(0.4)
            step(app, "\(name)-3-controls")
            // The button offers the other action after a tap (Pause while it plays; the 0:03 clip may have ended).
            let offered = playPause.label
            try require(["Play", "Pause"].contains(offered), "the button named Play or Pause (\(offered))", app)
            playPause.tap()
            try require(wait(playPause, label: offered == "Pause" ? "Play" : "Pause"), "the other action after a tap on \(offered)", app)
            step(app, "\(name)-4-toggled")
            try closeByButton(app, viewer, name: "\(name)-5-close")
            XCTAssertEqual(row.frame.midY, resting.midY, accuracy: 1, "the row is where it was after Close")

            tile.tap()
            try require(player.waitForExistence(timeout: 20), "the video in the viewer, again", app)
            pause(1.0)
            step(app, "\(name)-6-drag-cancel")
            drag(app, by: 50, hold: 0.4)
            pause(0.8)
            try require(viewer.exists, "the viewer after a short drag", app)
            step(app, "\(name)-7-drag-commit")
            drag(app, by: 230, hold: 0)
            try require(gone(viewer), "the viewer closed by the drag", app)
            pause(0.8)
            step(app, "\(name)-8-closed")
            XCTAssertEqual(row.frame.midY, resting.midY, accuracy: 1, "the row is where it was after the drag")
            app.terminate()
        }
    }

    /// The viewer's buttons (Aziz, 2026-12-14, on the photo viewer of an iPhone on iOS 26: "the bottom
    /// left quoted + button is unnecessary"): Reply at the bottom leading corner and Share across
    /// from it, the same size at the same height, and no Tapback button. For a photo and a video,
    /// light and dark, in iOS 26's viewer (`-cmux-conversation-photo-viewer-26`, so a run on a newer
    /// simulator shows it); Reply closes the viewer into the reply. The system's own viewer style
    /// (iOS 27: Close and Share in the top bar) has no Tapback button either.
    @MainActor
    func testViewerOffersReplyAndShareAndNoTapback() throws {
        for scene in [Scene.photo, .video] {
            for dark in [false, true] {
                let name = "actions-\(scene == .photo ? "photo" : "video")-\(dark ? "dark" : "light")"
                let app = launch(scene, dark: dark, extra: ["-cmux-conversation-photo-viewer-26", "YES"])
                let viewer = try open(scene, in: app)
                // iOS 26's viewer opens with its controls hidden: a tap brings them.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
                let reply = app.buttons["conversation.photoViewer.reply"]
                let share = app.buttons["conversation.photoViewer.share"]
                try require(reply.waitForExistence(timeout: 5), "the Reply button", app)
                try require(share.exists, "the Share button", app)
                pause(0.6)
                step(app, "\(name)-0-buttons")
                try requireNoTapbackButton(app)
                XCTAssertTrue(reply.isHittable && share.isHittable, "Reply and Share can be tapped")
                let screen = app.windows.firstMatch.frame
                XCTAssertEqual(reply.frame.width, share.frame.width, accuracy: 0.5, "Reply is as wide as Share: \(reply.frame) \(share.frame)")
                XCTAssertEqual(reply.frame.height, share.frame.height, accuracy: 0.5, "Reply is as tall as Share: \(reply.frame) \(share.frame)")
                XCTAssertEqual(reply.frame.midY, share.frame.midY, accuracy: 0.5, "Reply sits level with Share: \(reply.frame) \(share.frame)")
                XCTAssertEqual(reply.frame.minX - screen.minX, screen.maxX - share.frame.maxX, accuracy: 0.5,
                               "Reply is as far in from its side as Share: \(reply.frame) \(share.frame) in \(screen)")
                // Reply still works alone: the viewer closes and the message's reply opens.
                reply.tap()
                try require(gone(viewer), "the viewer closed by Reply", app)
                let thread = app.descendants(matching: .any).matching(identifier: "conversation.replyThread").firstMatch
                try require(thread.waitForExistence(timeout: 10), "the reply to the message", app)
                pause(0.6)
                step(app, "\(name)-1-reply")
                app.terminate()
            }
        }
        // The system's own style for this simulator's iOS.
        let app = launch(.photo, dark: false)
        let viewer = try open(.photo, in: app)
        let share = app.buttons["conversation.photoViewer.share"]
        if !(share.exists && share.isHittable) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        }
        try require(share.waitForExistence(timeout: 5), "the Share button in the system's style", app)
        pause(0.6)
        step(app, "actions-photo-system-style")
        try requireNoTapbackButton(app)
        try require(viewer.exists, "the viewer", app)
        app.terminate()
    }

    /// The way back brings the picture alone (Aziz, 2026-12-15, from a recording of an iPhone on
    /// iOS 27: "there's a gray rect background when the video / image returns to position briefly").
    /// The system's zoom moved the viewer's whole page back to the bubble: around a picture smaller
    /// than the page (the demo's recording, wider than tall) the page showed as a rectangle over the
    /// messages above and below the bubble. Now only the picture flies and the page fades evenly, so
    /// in every look at the return, by Close and by a drag let go, light and dark: outside the
    /// picture's path nothing that is black at rest turns gray, and the transcript shows through
    /// evenly (no part covered while another is clear). The looks are taken from another thread
    /// while this one taps or drags (a tap returns only once the app is at rest again).
    @MainActor
    func testReturningMediaBringsNoPageWithIt() throws {
        for dark in [false, true] {
            let app = launch(.video, dark: dark)
            let row = app.cells["conversation.message.msg_local_10"]
            pause(1.5)
            let screen = app.windows.firstMatch.frame
            let tile = row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7))
            let player = app.descendants(matching: .any).matching(identifier: "conversation.video.player").firstMatch
            let viewer = app.descendants(matching: .any).matching(identifier: "conversation.photoViewer").firstMatch
            for way in ["close", "drag"] {
                let name = "return-\(way)-\(dark ? "dark" : "light")"
                let rest = XCUIScreen.main.screenshot()
                // Read at rest: under a viewer that takes the transcript's place the row is not there to ask.
                let bubble = row.frame
                step(app, "\(name)-0-rest")
                tile.tap()
                try require(player.waitForExistence(timeout: 20), "the video in the viewer", app)
                try require(viewer.exists, "the viewer the video opened in", app)
                pause(1.0)
                // Where the picture travels: between its place in the viewer and its bubble.
                var path = bubble.union(player.frame)
                // The status bar is the system's, above the viewer and the transcript alike.
                var chrome = [CGRect(x: 0, y: 0, width: screen.width, height: 62)]
                let close = app.buttons["conversation.photoViewer.close"]
                let distance: CGFloat = 230
                if way == "close" {
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
                    try require(close.waitForExistence(timeout: 5), "the Close button", app)
                    pause(0.5)
                    // The viewer's own controls fade with its page; they are not the page.
                    let scrubber = app.descendants(matching: .any).matching(identifier: "conversation.video.scrubber").firstMatch
                    for control in [close, app.buttons["conversation.photoViewer.share"], scrubber] where control.exists {
                        chrome.append(control.frame.insetBy(dx: -8, dy: -8))
                    }
                } else {
                    path = path.union(player.frame.offsetBy(dx: 0, dy: distance))
                }
                step(app, "\(name)-1-opened")
                let watch = try XCTUnwrap(ReturnWatch(rest: rest, screen: screen, path: path.insetBy(dx: -16, dy: -16), chrome: chrome),
                                          "the transcript at rest could not be read")
                watch.start()
                if way == "close" {
                    close.tap()
                } else {
                    drag(app, by: distance, hold: 0)
                }
                let closed = gone(viewer)
                let looks = watch.stop()
                try require(closed, "the viewer closed (\(way))", app)
                pause(0.8)
                step(app, "\(name)-9-back")
                // The looks while the page was partly there: the return itself.
                let returning = looks.filter { $0.marks.veil > 0.03 && $0.marks.veil < 0.97 }
                for look in looks {
                    guard let png = look.png else { continue }
                    let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                    attachment.name = "chiefmedia~~\(name)-\(String(format: "5-returning-%03d", look.index))"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                let trace = looks.filter { $0.png != nil }.map { "\($0.index): \($0.marks)" }
                note("\(name)-page", "\(looks.count) looks, \(returning.count) of the return itself (spread: how unevenly the transcript shows; gray: black turned gray; veil: how much the page still covers): \(trace.joined(separator: " | "))")
                XCTAssertGreaterThan(looks.count, 5, "the return was looked at (\(way), \(dark ? "dark" : "light"))")
                // A drag is on its way for half a second and more, so a look always falls in it; Close's
                // return is over in less (one or two looks measured), so there it is not required.
                if way == "drag" {
                    XCTAssertFalse(returning.isEmpty, "a look caught the return itself (\(way), \(dark ? "dark" : "light"): \(looks.count) looks)")
                }
                if let look = looks.first {
                    XCTAssertGreaterThan(look.marks.lit, 400, "enough of the transcript outside the picture's path to read (\(look.marks))")
                    if dark { XCTAssertGreaterThan(look.marks.black, 400, "enough black outside the picture's path to read (\(look.marks))") }
                }
                let worstSpread = looks.map(\.marks.spread).max() ?? 0
                let worstGray = looks.map(\.marks.gray).max() ?? 0
                XCTAssertLessThan(worstSpread, 0.35, "the page fades evenly over the transcript, it does not cover a part of it (\(way), \(dark ? "dark" : "light"): \(trace))")
                // Over a light transcript too little is black at rest to read.
                if dark {
                    XCTAssertLessThan(worstGray, 0.10, "nothing black turns gray around the returning picture (\(way), dark: \(trace))")
                }
            }
            app.terminate()
        }
    }

    /// Opens the scene's photo or video in the viewer.
    @MainActor
    private func open(_ scene: Scene, in app: XCUIApplication) throws -> XCUIElement {
        let row = app.cells["conversation.message.msg_local_10"]
        let viewer = app.descendants(matching: .any).matching(identifier: "conversation.photoViewer").firstMatch
        switch scene {
        case .photo:
            reveal(row, in: app)
            try bubble(in: row, app).tap()
            try require(viewer.waitForExistence(timeout: 10), "the photo viewer", app)
        case .video:
            pause(1.5)
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7)).tap()
            let player = app.descendants(matching: .any).matching(identifier: "conversation.video.player").firstMatch
            try require(player.waitForExistence(timeout: 20), "the video in the viewer", app)
            try require(viewer.exists, "the viewer the video opened in", app)
        }
        pause(1.0)
        return viewer
    }

    /// No Tapback button in the viewer, by its identifier or by its name.
    @MainActor
    private func requireNoTapbackButton(_ app: XCUIApplication) throws {
        try require(!app.buttons["conversation.photoViewer.tapback"].exists, "no Tapback button (by identifier)", app)
        try require(!app.buttons["Tapback"].exists, "no button named Tapback", app)
    }

    /// A picture that has not arrived (`-cmux-conversation-media-load-delay`): its tile stands at
    /// its final size with a band sweeping across it, the picture then appears in the same frame;
    /// with Reduce Motion (`-cmux-conversation-reduce-motion`) the band does not move.
    @MainActor
    func testLoadingBandSweepsHoldsTheSizeAndIsStillUnderReduceMotion() throws {
        for dark in [false, true] {
            for reduceMotion in [false, true] {
                let name = "loading-\(dark ? "dark" : "light")\(reduceMotion ? "-reduce-motion" : "")"
                var extra = ["-cmux-conversation-media-load-delay", "30"]
                if reduceMotion { extra += ["-cmux-conversation-reduce-motion", "YES"] }
                let app = launch(.photo, dark: dark, extra: extra)
                let row = app.cells["conversation.message.msg_local_10"]
                reveal(row, in: app)
                let bubble = try self.bubble(in: row, app)
                // The transcript is at rest before the tile is measured.
                pause(0.6)
                let waiting = bubble.frame
                // Six looks at the tile over a second and a half: a sweep (0.7 s of every 1.4 s) crosses some of them.
                var shots: [XCUIScreenshot] = []
                for index in 0..<6 {
                    shots.append(XCUIScreen.main.screenshot())
                    if index == 2 { step(app, "\(name)-0-waiting") }
                    pause(0.22)
                }
                let moves = zip(shots, shots.dropFirst()).map { difference($0, $1, in: waiting) }
                let moved = moves.max() ?? -1
                note("\(name)-band", "frame-to-frame differences in the tile while loading: \(moves.map { String(format: "%.2f", $0) }.joined(separator: " "))")
                // A soft band, not the picture: far below what the picture's arrival changes.
                XCTAssertLessThan(moved, 20, "only the band moves while the picture loads (\(moves))")
                if reduceMotion {
                    XCTAssertLessThan(moved, 0.05, "the band is still under Reduce Motion (\(moves))")
                } else {
                    XCTAssertGreaterThan(moved, 0.15, "the band sweeps while the picture loads (\(moves))")
                }
                // The picture arrives in the same frame: nothing shifted.
                try require(waitForPicture(in: waiting, name: name), "the picture in the tile", app)
                pause(0.6)
                step(app, "\(name)-1-arrived")
                XCTAssertEqual(bubble.frame.minY, waiting.minY, accuracy: 0.5, "the tile's top did not move")
                XCTAssertEqual(bubble.frame.height, waiting.height, accuracy: 0.5, "the tile kept its height")
                XCTAssertEqual(bubble.frame.width, waiting.width, accuracy: 0.5, "the tile kept its width")
                // Loaded: nothing sweeps any more.
                let first = XCUIScreen.main.screenshot()
                pause(0.3)
                let still = difference(first, XCUIScreen.main.screenshot(), in: waiting)
                note("\(name)-loaded", String(format: "difference between two looks at the loaded picture: %.3f", still))
                XCTAssertLessThan(still, 0.05, "no band over the loaded picture")
                app.terminate()
            }
        }
    }

    /// A video whose poster has not arrived: the band under its play button, light and dark.
    @MainActor
    func testVideoPosterLoadingKeepsThePlayButton() throws {
        for dark in [false, true] {
            let name = "loading-video-\(dark ? "dark" : "light")"
            let app = launch(.video, dark: dark, extra: ["-cmux-conversation-media-load-delay", "15"])
            let row = app.cells["conversation.message.msg_local_10"]
            pause(0.6)
            // The video's tile: the row under its words (the row's lower two thirds).
            let whole = row.frame
            let waiting = whole.divided(atDistance: whole.height / 3, from: .minYEdge).remainder
            var shots: [XCUIScreenshot] = []
            for index in 0..<6 {
                shots.append(XCUIScreen.main.screenshot())
                if index == 1 { step(app, "\(name)-0-waiting") }
                if index == 3 { step(app, "\(name)-1-waiting") }
                pause(0.22)
            }
            let moves = zip(shots, shots.dropFirst()).map { difference($0, $1, in: waiting) }
            note("\(name)-band", "frame-to-frame differences in the tile while loading: \(moves.map { String(format: "%.2f", $0) }.joined(separator: " "))")
            XCTAssertGreaterThan(moves.max() ?? -1, 0.1, "the band sweeps under the play button (\(moves))")
            try require(waitForPicture(in: waiting, name: name), "the poster in the tile", app)
            pause(0.6)
            step(app, "\(name)-2-arrived")
            XCTAssertEqual(row.frame.minY, whole.minY, accuracy: 0.5, "the row did not move")
            XCTAssertEqual(row.frame.height, whole.height, accuracy: 0.5, "the row kept its height")
            app.terminate()
        }
    }

    // MARK: Steps

    @MainActor
    private func launch(_ scene: Scene, dark: Bool, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open", scene.argument,
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"] + extra
        app.launch()
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        XCTAssertTrue(app.cells[scene.lastRow].waitForExistence(timeout: 30), "the scene's last message\n\(app.debugDescription)")
        if scene == .video {
            // A relaunch shows the transcript it kept first (another scene's, or the recording as a
            // link); the scene is there once the row reads as a video.
            let video = app.cells.matching(NSPredicate(format: "identifier == 'conversation.message.msg_local_10' AND label CONTAINS 'Video, 0:03'")).firstMatch
            XCTAssertTrue(video.waitForExistence(timeout: 30), "the recording's row, as a video\n\(app.debugDescription)")
        }
        return app
    }

    /// The row's bubble element: for a photo alone, the photo's tile.
    @MainActor
    private func bubble(in row: XCUIElement, _ app: XCUIApplication) throws -> XCUIElement {
        let bubble = row.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.bubble.'")).firstMatch
        try require(bubble.waitForExistence(timeout: 10), "the row's bubble", app)
        return bubble
    }

    /// Close, after a tap brings the controls where they open hidden.
    @MainActor
    private func closeByButton(_ app: XCUIApplication, _ viewer: XCUIElement, name: String) throws {
        let close = app.buttons["conversation.photoViewer.close"]
        if !(close.exists && close.isHittable) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        }
        try require(close.waitForExistence(timeout: 5), "the Close button", app)
        pause(0.5)
        step(app, name)
        close.tap()
        try require(gone(viewer), "the viewer closed by its button", app)
        pause(0.8)
        step(app, "\(name)d")
    }

    /// A drag down from the middle of the screen by `points`, held `hold` seconds before the lift
    /// (held: let go at rest, so only the distance decides).
    @MainActor
    private func drag(_ app: XCUIApplication, by points: CGFloat, hold: TimeInterval) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: points))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: 420), thenHoldForDuration: hold)
    }

    @MainActor
    private func gone(_ element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: 10) == .completed
    }

    @MainActor
    private func wait(_ element: XCUIElement, label: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: 5) == .completed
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

    // MARK: Helpers

    /// Waits for the picture to replace the loading tile in `rect`: a change larger than the band
    /// makes (a sweep changes the tile by up to 8 gray levels, and passes) that then holds still.
    @MainActor
    private func waitForPicture(in rect: CGRect, name: String) -> Bool {
        let before = restingLook(in: rect)
        var trace: [String] = []
        defer { note("\(name)-arrival", "difference from the loading tile, every half second: \(trace.joined(separator: " "))") }
        // The picture is there when the tile differs from the resting loading tile by the same amount three
        // looks running: a second of stillness, longer than one pass of the band (0.7 s). A dark poster on
        // the dark tile differs by little (10.5 measured), so the amount alone does not tell them apart.
        var steady = 0
        var last = 0.0
        for _ in 0..<120 {
            pause(0.5)
            let change = difference(before, XCUIScreen.main.screenshot(), in: rect)
            trace.append(String(format: "%.1f", change))
            steady = change > 6 && abs(change - last) < 0.5 ? steady + 1 : 0
            if steady >= 2 { return true }
            last = change
        }
        return false
    }

    /// A look at the loading tile with no band over it: two looks a quarter second apart that agree (the
    /// band rests 0.7 s of every 1.4 s). Measured against a look with the band on it, every later look
    /// differed by a steady 8, which read as the picture having arrived.
    @MainActor
    private func restingLook(in rect: CGRect) -> XCUIScreenshot {
        var last = XCUIScreen.main.screenshot()
        for _ in 0..<12 {
            pause(0.25)
            let next = XCUIScreen.main.screenshot()
            if difference(last, next, in: rect) < 0.3 { return next }
            last = next
        }
        return last
    }

    /// A line of numbers kept with the run's attachments.
    @MainActor
    private func note(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = "chiefmedia~~note-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// How much two screenshots differ inside `rect` (screen points): the mean absolute difference
    /// of their gray levels, 0...255, at 48 x 48 samples. Negative when either could not be read.
    private func difference(_ a: XCUIScreenshot, _ b: XCUIScreenshot, in rect: CGRect) -> Double {
        guard let first = samples(a, rect), let second = samples(b, rect), first.count == second.count, !first.isEmpty else { return -1 }
        var sum = 0
        for index in first.indices { sum += abs(Int(first[index]) - Int(second[index])) }
        return Double(sum) / Double(first.count)
    }

    private func samples(_ shot: XCUIScreenshot, _ rect: CGRect) -> [UInt8]? {
        let image = shot.image
        let scale = image.scale
        let crop = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let cropped = image.cgImage?.cropping(to: crop) else { return nil }
        let side = 48
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }

    /// A screenshot named for the step, and its wall clock for the recording.
    @MainActor
    private func step(_ app: XCUIApplication, _ name: String) {
        print("CHIEFMEDIA \(name) wall=\(Date().timeIntervalSince1970)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "chiefmedia~~\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func require(_ ok: Bool, _ what: String, _ app: XCUIApplication) throws {
        guard !ok else { return }
        step(app, "miss-\(what.replacingOccurrences(of: " ", with: "-"))")
        print("CHIEFMEDIA-TREE \(what)\n\(app.debugDescription)")
        throw Miss(what: what)
    }

    /// A step that did not happen; thrown, so the test stops there and says which.
    struct Miss: LocalizedError {
        var what: String
        var errorDescription: String? { "missing: \(what)" }
    }
}

/// Looks at the screen from its own thread, as fast as the simulator hands screenshots over, while
/// the test's thread taps or drags, and reads each look against the transcript at rest.
///
/// A look is read outside the picture's `path` and the viewer's `chrome` (screen points):
/// - `spread`: among the points lit at rest (bubbles, words, a light background), how unevenly
///   they show now: the gap between the 5th and the 95th percentile of now / rest. An even veil
///   dims them all alike (0); a page lying over some of them leaves those dark and the rest clear.
/// - `gray`: the share of the points black at rest that are a neutral gray now.
/// - `veil`: how much darker the lit points are on the whole (1: covered, 0: clear).
private final class ReturnWatch: @unchecked Sendable {
    struct Marks: Sendable, CustomStringConvertible {
        var spread: Double, gray: Double, veil: Double, lit: Int, black: Int
        var description: String { String(format: "spread %.2f gray %.3f veil %.2f lit %d black %d", spread, gray, veil, lit, black) }
    }

    struct Look: Sendable {
        var index: Int
        var marks: Marks
        /// The look itself, kept for the ones that show the return (and a few around it).
        var png: Data?
    }

    private static let width = 201
    private let height: Int
    private let before: [UInt8]
    /// Per sample: 0 outside what is read (the picture's path, the chrome), 1 read.
    private let read: [Bool]
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var running = true
    private var looks: [Look] = []

    init?(rest: XCUIScreenshot, screen: CGRect, path: CGRect, chrome: [CGRect]) {
        let width = Self.width
        let height = Int((CGFloat(width) * screen.height / max(screen.width, 1)).rounded())
        guard let image = rest.image.cgImage, let before = Self.colors(image, width: width, height: height) else { return nil }
        self.height = height
        self.before = before
        var read = [Bool](repeating: true, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let point = CGPoint(x: (CGFloat(x) + 0.5) * screen.width / CGFloat(width), y: (CGFloat(y) + 0.5) * screen.height / CGFloat(height))
                if path.contains(point) || chrome.contains(where: { $0.contains(point) }) { read[y * width + x] = false }
            }
        }
        self.read = read
    }

    func start() {
        Thread.detachNewThread { [self] in
            var index = 0
            var kept = 0
            // At most 20 s of looks: the tap or drag, the return, and the wait for the viewer to be gone.
            let deadline = Date().addingTimeInterval(20)
            while isRunning, Date() < deadline {
                autoreleasepool {
                    guard let shot = Self.screenshot(), let image = shot.image.cgImage,
                          let now = Self.colors(image, width: Self.width, height: height) else { return }
                    let marks = measure(now)
                    // Keep the looks that show something of the page, to see and to attach: 24 at most.
                    let shows = (marks.veil > 0.03 && marks.veil < 0.97) || marks.spread > 0.1 || marks.gray > 0.02
                    let keep = shows && kept < 24
                    if keep { kept += 1 }
                    lock.lock()
                    looks.append(Look(index: index, marks: marks, png: keep ? shot.pngRepresentation : nil))
                    lock.unlock()
                }
                index += 1
            }
            finished.signal()
        }
    }

    /// Ends the watch and hands over every look, in order.
    func stop() -> [Look] {
        lock.lock()
        running = false
        lock.unlock()
        _ = finished.wait(timeout: .now() + 30)
        lock.lock()
        defer { lock.unlock() }
        return looks
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// The main screen's screenshot, asked for by name: XCTest marks its own call for the main
    /// thread, where the tap or drag being watched is running.
    private static func screenshot() -> XCUIScreenshot? {
        guard let type = NSClassFromString("XCUIScreen") else { return nil }
        let screen = (type as AnyObject).perform(NSSelectorFromString("mainScreen"))?.takeUnretainedValue()
        return screen?.perform(NSSelectorFromString("screenshot"))?.takeUnretainedValue() as? XCUIScreenshot
    }

    private func measure(_ after: [UInt8]) -> Marks {
        var ratios: [Double] = []
        var black = 0, gray = 0
        for sample in 0..<(Self.width * height) where read[sample] {
            let i = sample * 4
            let was = (Int(before[i]), Int(before[i + 1]), Int(before[i + 2]))
            let nowIs = (Int(after[i]), Int(after[i + 1]), Int(after[i + 2]))
            let wasLight = (was.0 * 299 + was.1 * 587 + was.2 * 114) / 1000
            let isLight = (nowIs.0 * 299 + nowIs.1 * 587 + nowIs.2 * 114) / 1000
            if max(was.0, was.1, was.2) <= 8 {
                black += 1
                let low = min(nowIs.0, nowIs.1, nowIs.2), high = max(nowIs.0, nowIs.1, nowIs.2)
                if low >= 14, high <= 80, high - low <= 10 { gray += 1 }
            } else if wasLight >= 30 {
                ratios.append(min(1.5, Double(isLight) / Double(wasLight)))
            }
        }
        ratios.sort()
        func percentile(_ share: Double) -> Double {
            ratios.isEmpty ? 0 : ratios[min(ratios.count - 1, Int(Double(ratios.count) * share))]
        }
        return Marks(spread: percentile(0.95) - percentile(0.05), gray: black == 0 ? 0 : Double(gray) / Double(black),
                     veil: max(0, 1 - percentile(0.5)), lit: ratios.count, black: black)
    }

    /// The image's colors at `width` x `height` samples, four bytes each (red, green, blue, unused).
    private static func colors(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }
}
