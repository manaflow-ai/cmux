import UIKit
import XCTest

/// T48 (Aziz, 2026-12-05): "the transition from any login screen to onboarding should be smoother",
/// then "code success to onboarding had no transition for me". Every way into the signed-in app and
/// back out, with the mock account (DEBUG `CMUX_MOBILE_MOCK_AUTH`, signed out by `CMUX_MOBILE_CLEAR_AUTH`,
/// each sign-in taking `CMUX_MOBILE_MOCK_AUTH_DELAY` as a network round trip would):
///
/// - email: the code step's last character verifies, and setup opens (default and accessibility text);
/// - a provider row (Google; Apple and GitHub end in the same `CmuxMobileAuthModel.signIn(with:)`);
///   setup opens on its arrival moment (the chevron, "Welcome, Aziz.", the account): that is the screen
///   these routes judge, held (`-cmux-mobile-setup-moment arrival`) so the meter's run ends on it;
/// - the arrival lifting by itself into setup's first page, and at a tap, the page still once it is in;
/// - a returning account (setup done) by email and by provider, into Home;
/// - sign-out from Settings, back to Welcome.
///
/// The app reads its window at every display frame from the update that changes its screen until the
/// next one has settled (`-cmux-mobile-handoff-meter`, `HandoffMeter`), and the test judges those
/// frames (`HandoffFrames`): the next screen comes over several frames, never in one (a cut: the
/// email sheet fully up in one frame, setup in the next); no frame is the bare background; the screen
/// that arrives holds still while it comes in and once it is there. A screenshot loop read one frame in five, which cannot
/// tell a sheet that vanished from one that slid away fast. Light and dark. The run's `video` films
/// it; `reducemotion=1` runs it with Reduce Motion.
///
/// The main thread's holds are budgeted too (`HandoffStalls`, in its own CPU time): the next screen's first
/// build, the work between two frames while the screen moves, and work that waits for the motion
/// (`ScreenHandoff`) run after it. Each route runs once and is judged on what it read: a hold that hides
/// the motion is a failure, not a retry.
final class SignInHandoffUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    /// Email code to setup: Aziz's route.
    @MainActor func testEmailCodeHandsOffToSetup() {
        for look in ["light", "dark"] { emailRoute(look, setupDone: false) }
    }

    @MainActor func testEmailCodeHandsOffToSetupAtAccessibilityText() {
        emailRoute("light", setupDone: false, largeType: true)
    }

    /// An account that finished setup before (on this phone) goes straight to Home.
    @MainActor func testEmailCodeHandsOffToHomeForAReturningAccount() {
        emailRoute("dark", setupDone: true)
    }

    @MainActor func testProviderHandsOffToSetup() {
        for look in ["light", "dark"] { providerRoute(look, setupDone: false) }
    }

    /// The arrival moment after a sign-in lifts by itself: setup's first page is there, usable and still.
    @MainActor func testArrivalLiftsIntoSetupByItself() {
        for look in ["dark", "light"] { arrivalRoute(look, taps: false) }
    }

    /// A tap on the arrival lifts it at once.
    @MainActor func testATapLiftsTheArrival() {
        arrivalRoute("dark", taps: true)
    }

    @MainActor func testProviderHandsOffToHomeForAReturningAccount() {
        providerRoute("light", setupDone: true)
    }

    @MainActor func testSignOutHandsBackToWelcome() {
        for look in ["light", "dark"] { signOutRoute(look) }
    }

    // MARK: Routes

    @MainActor private func emailRoute(_ look: String, setupDone: Bool, largeType: Bool = false) {
        let name = "email\(setupDone ? "-returning" : "")\(largeType ? "-ax" : "")-\(look)"
        let app = launch(look, signedIn: false, setupDone: setupDone, largeType: largeType,
                         extra: ["-cmux-mobile-email", "someone@example.com"] + (setupDone ? [] : Self.heldArrival))
        defer { app.terminate() }
        let checkEmail = app.staticTexts["Check your email"]
        XCTAssertTrue(checkEmail.waitForExistence(timeout: 40), "\(name): the code step\n\(app.debugDescription)")
        let field = app.textFields["Code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(name): the code field\n\(app.debugDescription)")
        // The code step focuses its field as it opens; once in a few dozen runs on a loaded host it had not
        // yet, and typing found no keyboard focus.
        if !app.keyboards.firstMatch.waitForExistence(timeout: 5) {
            field.tap()
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        }
        // A fresh simulator covers its first letter keyboard with the "slide to type" tip.
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 1.5) { tip.tap() }
        field.typeText("42424")
        pause(0.8)
        mark("\(name): the code's last character")
        field.typeText("2")
        let arrived = setupDone ? app.tabBars.firstMatch : arrival(in: app)
        let meter = meterRun(app, name)
        XCTAssertTrue(arrived.waitForExistence(timeout: 10), "\(name): signed in, \(setupDone ? "Home" : "setup")\n\(app.debugDescription)")
        XCTAssertFalse(checkEmail.exists, "\(name): the code step is gone once \(setupDone ? "Home" : "setup") is there")
        XCTAssertFalse(app.buttons["Continue with email"].exists, "\(name): Welcome is gone once \(setupDone ? "Home" : "setup") is there")
        // The email sheet slides down with sign-in's keyboard (one moving part), unless Reduce Motion
        // fades the screen over it (the fade and the sheet: two).
        let slides = (meter?.events.filter { $0.what == "started" }.count ?? 0) < 2
        judge(name, meter: meter, app: app, arrived: arrived, home: setupDone, slides: slides)
    }

    @MainActor private func providerRoute(_ look: String, setupDone: Bool) {
        let name = "provider\(setupDone ? "-returning" : "")-\(look)"
        let app = launch(look, signedIn: false, setupDone: setupDone, extra: setupDone ? [] : Self.heldArrival)
        defer { app.terminate() }
        let google = app.buttons["Continue with Google"]
        XCTAssertTrue(google.waitForExistence(timeout: 40), "\(name): Welcome\n\(app.debugDescription)")
        pause(3.5)  // the welcome's intro settles
        mark("\(name): Continue with Google")
        google.tap()
        let arrived = setupDone ? app.tabBars.firstMatch : arrival(in: app)
        let meter = meterRun(app, name)
        XCTAssertTrue(arrived.waitForExistence(timeout: 10), "\(name): signed in\n\(app.debugDescription)")
        XCTAssertFalse(google.exists, "\(name): Welcome is gone once the next screen is there")
        judge(name, meter: meter, app: app, arrived: arrived, home: setupDone)
    }

    /// Sign-in with nothing held: the arrival shows the account, then lifts (by itself after its hold, or
    /// at a tap) and setup's first page is there, its Continue reachable, nothing moving once it is in.
    @MainActor private func arrivalRoute(_ look: String, taps: Bool) {
        let name = "arrival-\(taps ? "tap" : "lifts")-\(look)"
        let app = launch(look, signedIn: false, setupDone: false, meter: false, extra: taps ? Self.heldArrival : [])
        defer { app.terminate() }
        let google = app.buttons["Continue with Google"]
        XCTAssertTrue(google.waitForExistence(timeout: 40), "\(name): Welcome\n\(app.debugDescription)")
        pause(3.5)  // the welcome's intro settles
        google.tap()
        let moment = arrival(in: app)
        let next = app.buttons["setup.intro.continue"]
        XCTAssertTrue(moment.waitForExistence(timeout: 10), "\(name): the arrival moment\n\(app.debugDescription)")
        XCTAssertEqual(moment.label, "Welcome, Aziz. Signed in as aziz@example.com", "\(name): the arrival greets the account")
        XCTAssertFalse(next.exists, "\(name): the page under the arrival is not reachable while it shows")
        mark("\(name): the arrival")
        if taps {
            pause(2.5)
            XCTAssertTrue(moment.exists, "\(name): a held arrival stays until the tap")
            moment.tap()
        }
        XCTAssertTrue(next.waitForExistence(timeout: taps ? 2 : 6), "\(name): setup's first page after the arrival\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Your terminals"].waitForExistence(timeout: 2), "\(name): the tour's first heading")
        pause(2.0)  // the lift and the page's entrance
        XCTAssertFalse(moment.exists, "\(name): the arrival is gone")
        XCTAssertTrue(next.isHittable, "\(name): Continue is reachable")
        let settled = XCUIScreen.main.screenshot()
        pause(1.2)
        let later = XCUIScreen.main.screenshot()
        if let a = HandoffPixels(settled.image, width: 118), let b = HandoffPixels(later.image, width: 118) {
            XCTAssertLessThan(a.distance(b), 1.0, "\(name): the first page changed after it settled")
        }
        let shot = XCTAttachment(screenshot: later)
        shot.name = "\(name)-first-page"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Setup's arrival moment, one accessibility element while it shows.
    @MainActor private func arrival(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["setup.arrival"].firstMatch
    }

    /// Holds setup's arrival moment on screen (it lifts at a tap only).
    private static let heldArrival = ["-cmux-mobile-setup-moment", "arrival"]

    @MainActor private func signOutRoute(_ look: String) {
        let name = "sign-out-\(look)"
        let app = launch(look, signedIn: true, setupDone: true, extra: ["-cmux-mobile-tab", "settings"])
        defer { app.terminate() }
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 40), "\(name): Settings\n\(app.debugDescription)")
        // The row is at the end of the list, drawn once scrolled to.
        let logout = app.buttons["settings.logout"]
        for _ in 0..<10 where !(logout.exists && logout.isHittable) { app.swipeUp() }
        XCTAssertTrue(logout.isHittable, "\(name): Sign out in Settings\n\(app.debugDescription)")
        logout.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == 'Sign out' AND identifier != 'settings.logout'")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "\(name): the confirmation\n\(app.debugDescription)")
        pause(1.0)
        mark("\(name): Sign out")
        confirm.tap()
        let welcome = app.buttons["Continue with email"]
        let meter = meterRun(app, name)
        XCTAssertTrue(welcome.waitForExistence(timeout: 10), "\(name): Welcome\n\(app.debugDescription)")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "\(name): Home is gone once Welcome is there")
        judge(name, meter: meter, app: app, arrived: welcome, home: false)
    }

    // MARK: Judging

    /// Judges the meter's frames (see the class comment), the main thread's holds (`HandoffStalls`), and
    /// that the arrived screen stays put after. `home`: the screen that arrives is Home, whose mock
    /// content may move once there, and whose warm-ups wait for the motion (`ScreenHandoff`); setup's
    /// arrival moment (held) and Welcome have nothing moving of their own, so they must not change once settled.
    /// `slides`: the screen being left slides away (the email sheet) rather than fading, so how much of the
    /// next screen shows can dip as the sheet's own content passes over it, and `receded` is not judged.
    @MainActor private func judge(_ name: String, meter: MeterRun?, app: XCUIApplication, arrived: XCUIElement, home: Bool,
                                  slides: Bool = false) {
        pause(0.5)
        let frame = arrived.frame
        let settled = XCUIScreen.main.screenshot()
        pause(1.2)
        let later = XCUIScreen.main.screenshot()
        XCTAssertEqual(arrived.frame.minY, frame.minY, accuracy: 0.5, "\(name): the arriving screen's control stays put")
        XCTAssertEqual(arrived.frame.minX, frame.minX, accuracy: 0.5, "\(name): the arriving screen's control stays put")
        if !home, let a = HandoffPixels(settled.image, width: 118), let b = HandoffPixels(later.image, width: 118) {
            XCTAssertLessThan(a.distance(b), 1.0, "\(name): the screen changed after it settled")
        }
        guard let meter else { return }
        guard let verdict = HandoffFrames(meter.frames) else {
            XCTFail("\(name): the meter's frames could not be read (\(meter.frames.count))")
            return
        }
        let stalls = HandoffStalls(meter.frames, verdict, events: meter.events)
        print("T48-HANDOFF \(name) \(verdict.summary) \(stalls.summary)")
        attach(name, frames: meter.frames, verdict: verdict, events: meter.events)
        XCTAssertGreaterThan(verdict.span, 6, "\(name): the screens before and after differ (\(verdict.summary))")
        XCTAssertNotNil(verdict.arrivedAt, "\(name): the next screen settled within the meter's run (\(verdict.summary))")
        XCTAssertTrue(verdict.blankFrames.isEmpty,
                      "\(name): \(verdict.blankFrames.count) frames showed only the background: \(verdict.blankFrames) (\(verdict.summary))")
        if let cut = verdict.cut {
            XCTFail("\(name): \(Int(cut.share * 100))% of the next screen came between frame \(cut.index - 1) and frame \(cut.index), \(Int(cut.gapMs)) ms apart: a cut, or a motion the main thread held unread (\(verdict.summary))")
        }
        if !verdict.movedUnread {
            XCTAssertGreaterThanOrEqual(verdict.betweenFrames, HandoffFrames.minBetweenFrames,
                                        "\(name): \(verdict.betweenFrames) frames between the screen being left and the next one (\(verdict.summary))")
        }
        if !home && !slides {
            XCTAssertLessThanOrEqual(verdict.receded, HandoffFrames.recededShare,
                                     "\(name): the next screen moved while it came in: its share fell back \(Int(verdict.receded * 100))% (\(verdict.summary))")
            XCTAssertTrue(verdict.movedAfterArriving.isEmpty,
                          "\(name): the screen moved after it arrived: frames \(verdict.movedAfterArriving) (\(verdict.summary))")
        }
        // The stall budget, in the main thread's own CPU time.
        XCTAssertLessThanOrEqual(stalls.firstCPUMs, HandoffStalls.firstBudgetMs,
                                 "\(name): the main thread worked \(Int(stalls.firstCPUMs)) ms before the first frame after the change (\(stalls.summary))")
        XCTAssertLessThanOrEqual(stalls.motionCPUMs, HandoffStalls.motionBudgetMs,
                                 "\(name): the main thread worked \(Int(stalls.motionCPUMs)) ms between two frames while the screen moved (\(stalls.summary))")
        XCTAssertTrue(stalls.ranEarly.isEmpty,
                      "\(name): work that waits for the change of screen ran while the screen still moved: \(stalls.ranEarly) (\(stalls.summary))")
        if home {
            for warmUp in HandoffStalls.homeWarmUps {
                XCTAssertTrue(stalls.ran.contains { $0.name == warmUp }, "\(name): \(warmUp) ran once the screen was still (\(stalls.summary))")
            }
        }
    }

    // MARK: Helpers

    @MainActor private func launch(_ look: String, signedIn: Bool, setupDone: Bool, largeType: Bool = false,
                                   meter: Bool = true, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if !signedIn { app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1" }
        // The code's check and a provider's sign-in take as long as a network round trip would, so
        // their spinners show, and the action that starts them has returned before they end.
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH_DELAY"] = String(Self.mockDelay)
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", setupDone ? "YES" : "NO",
                                "-cmuxMobile.settings.appearance", look]
        if meter { app.launchArguments.append("-cmux-mobile-handoff-meter") }
        if largeType { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launchArguments += extra
        app.launch()
        return app
    }

    /// The mock account's round trip (`CMUX_MOBILE_MOCK_AUTH_DELAY`) and the meter's run (`HandoffMeter.duration`).
    private static let mockDelay: TimeInterval = 1.2
    private static let meterSeconds: TimeInterval = 2.0

    /// The meter's frames and events of the hand-off, once its run has ended (`HandoffMeter`'s probe says `done=1`).
    /// The round trip and the meter's run pass first with no query to the app: a query snapshots the
    /// app's accessibility tree on its main thread, where the meter reads its frames, and a stall over
    /// the end of a fade would read as a cut.
    @MainActor private func meterRun(_ app: XCUIApplication, _ name: String) -> MeterRun? {
        pause(Self.mockDelay + Self.meterSeconds + 0.5)
        let probe = app.staticTexts["debug.handoff-meter"].firstMatch
        guard probe.waitForExistence(timeout: 15) else {
            XCTFail("\(name): no hand-off meter: the screen never changed\n\(app.debugDescription)")
            return nil
        }
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'done=1'"), object: probe)
        guard XCTWaiter().wait(for: [done], timeout: 20) == .completed else {
            XCTFail("\(name): the hand-off meter did not finish: \(probe.value as? String ?? "nil")")
            return nil
        }
        let value = probe.value as? String ?? ""
        guard let dir = value.split(separator: " ").first(where: { $0.hasPrefix("dir=") })
            .map({ String($0.dropFirst(4)).replacingOccurrences(of: "%20", with: " ") }),
              let index = try? String(contentsOfFile: dir + "/index.txt", encoding: .utf8) else {
            XCTFail("\(name): the hand-off meter's frames are not readable: \(value)")
            return nil
        }
        var frames: [MeterFrame] = []
        var unreadable: [String] = []
        for line in index.split(separator: "\n") {
            var fields: [String: String] = [:]
            for part in line.split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2 { fields[pair[0]] = pair[1] }
            }
            guard let n = fields["n"].flatMap(Int.init), let t = fields["t"].flatMap(Double.init),
                  let image = UIImage(contentsOfFile: dir + String(format: "/%03d.png", n)),
                  let pixels = HandoffPixels(image) else {
                unreadable.append(String(line))
                continue
            }
            frames.append(MeterFrame(t: t, gapMs: fields["gap"].flatMap(Double.init) ?? 0, cpuMs: fields["cpu"].flatMap(Double.init) ?? 0,
                                     image: image, pixels: pixels))
        }
        XCTAssertTrue(unreadable.isEmpty, "\(name): \(unreadable.count) of the meter's frames are not readable: \(unreadable.prefix(3))")
        // `t=<s> started|still|ran <name>` (`ScreenHandoff`); none when nothing waited.
        let events = ((try? String(contentsOfFile: dir + "/events.txt", encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0].hasPrefix("t="), let t = Double(parts[0].dropFirst(2)) else { return nil as MeterEvent? }
            return MeterEvent(t: t, what: parts[1])
        }
        return MeterRun(frames: frames, events: events)
    }

    /// The frames from just before the screen started to change to just after it arrived, as one
    /// picture, and every frame's measures as text.
    @MainActor private func attach(_ name: String, frames: [MeterFrame], verdict: HandoffFrames, events: [MeterEvent]) {
        let first = max(0, (verdict.leftAt ?? 0) - 1)
        let last = min(frames.count - 1, (verdict.arrivedAt ?? frames.count - 1) + 2)
        var picks = Array(first...last)
        if picks.count > 24 { picks = (0..<24).map { picks[$0 * (picks.count - 1) / 23] } }
        let size = frames[0].image.size
        let tile = CGSize(width: size.width * 2, height: size.height * 2)
        let label: CGFloat = 26
        let columns = min(8, picks.count)
        let rows = (picks.count + columns - 1) / columns
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sheet = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(columns) * (tile.width + 4) + 4,
                                                         height: CGFloat(rows) * (tile.height + label + 4) + 4), format: format).image { context in
            UIColor.gray.setFill()
            context.fill(CGRect(origin: .zero, size: context.format.bounds.size))
            for (slot, index) in picks.enumerated() {
                let origin = CGPoint(x: 4 + CGFloat(slot % columns) * (tile.width + 4), y: 4 + CGFloat(slot / columns) * (tile.height + label + 4))
                UIColor.black.setFill()
                context.fill(CGRect(x: origin.x, y: origin.y, width: tile.width, height: label))
                let bad = verdict.blankFrames.contains(index) || index == verdict.cut?.index
                let text = String(format: "#%d %d ms\nnext %.0f%%", index, Int(frames[index].t * 1000), verdict.newShares[index] * 100)
                (text as NSString).draw(in: CGRect(x: origin.x + 2, y: origin.y + 1, width: tile.width - 4, height: label),
                                        withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 9, weight: .medium),
                                                         .foregroundColor: bad ? UIColor.systemRed : UIColor.white])
                frames[index].image.draw(in: CGRect(x: origin.x, y: origin.y + label, width: tile.width, height: tile.height))
            }
        }
        let strip = XCTAttachment(image: sheet)
        strip.name = "handoff~\(name)~frames"
        strip.lifetime = .keepAlways
        add(strip)
        let values = XCTAttachment(string: verdict.summary + "\n" + frames.indices.map {
            String(format: "#%d t=%.4f gap=%.1f cpu=%.1f next=%.3f to-go=%.3f%@", $0, frames[$0].t, frames[$0].gapMs, frames[$0].cpuMs, verdict.newShares[$0],
                   verdict.distances[$0] / max(verdict.span, 0.001), verdict.blankFrames.contains($0) ? " BLANK" : "")
        }.joined(separator: "\n") + events.map { String(format: "\n@ t=%.4f %@", $0.t, $0.what) }.joined())
        values.name = "handoff~\(name)~values"
        values.lifetime = .keepAlways
        add(values)
    }

    /// A named moment, for cutting the run's recording: the attachment's timestamp is when it happened.
    @MainActor private func mark(_ step: String) {
        let note = XCTAttachment(string: step)
        note.name = "mark~\(step)"
        note.lifetime = .keepAlways
        add(note)
    }

    /// Paces the run: nothing waits on it.
    @MainActor private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

/// One frame the app's hand-off meter read: when (seconds from the screen change), the gap from the
/// frame before, the main thread's own CPU time in that gap (the meter's reads left out), and its pixels.
private struct MeterFrame {
    let t: TimeInterval
    let gapMs: Double
    let cpuMs: Double
    let image: UIImage
    let pixels: HandoffPixels
}

/// What `ScreenHandoff` did during the meter's run, seconds from the screen change: `started`, `still`
/// (the change's motion ended), `ran <name>` (work that waited for it ran).
private struct MeterEvent {
    let t: TimeInterval
    let what: String
}

private struct MeterRun {
    let frames: [MeterFrame]
    let events: [MeterEvent]
}

/// The main thread's holds over one hand-off (T48: a 530 to 890 ms hold on every returning account's way
/// into Home, on the base and with the first version of the motion). Budgeted in the main thread's own
/// CPU time between two frames (`cpu=`), which a loaded host does not stretch; the wall-clock gaps are
/// reported beside it.
///
/// - `first`: from the change to the first frame read after it: the update that changes the screen and
///   the next screen's first build. Home's is the largest (its tab bar, navigation and search bars,
///   list and sidebar).
/// - `motion`: the largest hold between two frames while the screen moves (from a frame that already
///   shows the next screen coming, `movingShare`, to the one where it arrived): frames the render server
///   drew and the meter could not read. The gap into the motion's first frame is not one: the sheet's
///   dismissal starts in the update after Home's first frame (UIKit's second layout pass and the
///   presentation, 20 to 80 ms), and the frames judge any step across it.
/// - `ranEarly`: work that waits for the motion (`ScreenHandoff.whenStill`) and ran before the screen
///   stopped moving (the last frame before the next screen arrived, or the motion's end, `still`, when
///   that comes first: Home's own content may change after it arrived). Home's warm-ups (New Message's
///   views, the terminal engine) ran as Home first appeared, 80 to 200 ms gaps inside the motion.
private struct HandoffStalls {
    /// Home's first build worked 450 to 870 ms of wall time on fleet hosts (a DEBUG build, under load);
    /// setup's and Welcome's 80 to 290 ms. Over a second, the person waits on a frozen screen.
    static let firstBudgetMs = 1000.0
    /// Six display frames of the main thread's own work between two frames read while the screen moves.
    /// The largest such hold left is UIKit's: under Reduce Motion the email sheet's dismissal and Home's
    /// second layout pass, about 60 ms, a frame into the crossfade (the render server keeps fading).
    /// Home's warm-ups (40 to 60 ms and about 35 ms) are caught by when they ran (`ranEarly`) instead.
    static let motionBudgetMs = 100.0
    /// A frame showing this share of the next screen has started to move.
    static let movingShare = 0.02
    /// Home's work that waits for the motion, by `ScreenHandoff.whenStill` name.
    static let homeWarmUps = ["new-message", "terminal-engine"]

    let firstMs: Double
    let firstCPUMs: Double
    let motionMs: Double
    let motionCPUMs: Double
    let ran: [(name: String, t: TimeInterval)]
    let ranEarly: [String]
    private let moving: TimeInterval
    private let still: TimeInterval?

    init(_ frames: [MeterFrame], _ verdict: HandoffFrames, events: [MeterEvent]) {
        let first = frames.indices.first { $0 > 0 && frames[$0].t > 0 } ?? frames.count - 1
        let still = events.last { $0.what == "still" }?.t
        let arrived = verdict.arrivedAt ?? frames.count - 1
        // The last frame before the one that arrived: the screen was still moving there.
        let moving = min(frames[max(0, arrived - 1)].t, still ?? .infinity)
        let motion = frames.indices.filter { index in
            index > first && index <= arrived && verdict.newShares[index - 1] >= Self.movingShare && frames[index].t <= (still ?? .infinity)
        }.map { frames[$0] }
        firstMs = frames[...first].map(\.gapMs).max() ?? 0
        firstCPUMs = frames[...first].map(\.cpuMs).reduce(0, +)
        motionMs = motion.map(\.gapMs).max() ?? 0
        motionCPUMs = motion.map(\.cpuMs).max() ?? 0
        let ran = events.compactMap { $0.what.hasPrefix("ran ") ? (name: String($0.what.dropFirst(4)), t: $0.t) : nil }
        self.moving = moving
        self.still = still
        self.ran = ran
        ranEarly = ran.filter { $0.t < moving }.map { String(format: "%@ at %.0f ms", $0.name, $0.t * 1000) }
    }

    var summary: String {
        String(format: "first=%.0fms(cpu %.0f) motion=%.0fms(cpu %.0f) moving-until=%.0fms still=%@ ran=[%@]",
               firstMs, firstCPUMs, motionMs, motionCPUMs, moving * 1000,
               still.map { String(format: "%.0fms", $0 * 1000) } ?? "-",
               ran.map { String(format: "%@@%.0fms", $0.name, $0.t * 1000) }.joined(separator: ","))
    }
}

/// The meter's frames of one hand-off. Frame 0 is the screen being left, read in the update that
/// changed it; the last frame is the screen that arrived, settled. Measured over the pixels where those
/// two differ:
///
/// - `newShares`: how much of the next screen each frame shows, from its colors: 0 at frame 0, 1 once
///   it is there. A crossfade raises it a little each frame; a slide, by the part it has uncovered;
///   a cut, from about 0 to about 1 between two frames.
/// - `distances`: how far each frame is from the settled screen (mean channel difference, 0 to 255).
private struct HandoffFrames {
    /// This share of the next screen or more coming between two frames is a cut. A cut: setup came at
    /// once when the email sheet went (T48), 58 to 100% of it between two frames. A crossfade or a
    /// sheet's slide over a quarter of a second or more brings at most about a third between two
    /// display frames.
    static let cutShare = 0.5
    /// The meter reads on the main thread; a sheet's slide and a fade run in the render server. Two
    /// frames at most this far apart (one display frame, or a little late) show every step: a step of
    /// `cutShare` between them is a cut (`clearStep`). Every cut on the base came between
    /// two frames 17 ms apart, or across a stall into the settled screen. The meter reads every
    /// display frame at the median; a frame is missed now and then.
    static let judgedGapMs = 25.0
    /// Across a longer gap the motion went on unread (`unclearStep`). A step that ends on the next
    /// screen (`arrivedShare`) from `cutShare` or more below it cannot be told from a cut, whatever the
    /// gap: judged as one. Across a gap up to `unreadGapMs` (a read or two missed) the step is a cut at
    /// `missedReadCutShare`, or `twoMissedReadsCutShare` past `oneMissedReadGapMs`.
    ///
    /// Across a longer stall that ends short of the next screen (the main thread held: Home's first
    /// build, 0.5 to 0.7 s on a loaded fleet host) the frames show the motion was still going:
    /// `movedUnread`. T48's returning account: 54% across a 647 ms gap, the sheet two thirds of the
    /// way down and sliding in that frame (the recording shows the slide over 16 frames).
    static let unreadGapMs = 50.0
    static let arrivedShare = 0.9
    /// Two or three display frames of a motion bring more than one: Reduce Motion's `snap` crossfade
    /// (0.25 s) brought up to 41% across two frames on a quiet host, and 56 to 60% across 32 to 39 ms
    /// gaps on a loaded one, then 73, 83, 90%. Every cut on the
    /// base brought 58 to 100% within one display frame, so one with a read missed beside it brings this
    /// or more, unless it is one of the smallest (58 to 74%, ending short of `arrivedShare`).
    static let missedReadCutShare = 0.75
    /// Past this gap two reads were missed: three display frames of that crossfade brought 70 to 73%
    /// (the same runs, a read dropped from them), so a cut there brings this or more.
    static let oneMissedReadGapMs = 37.0
    static let twoMissedReadsCutShare = 0.85
    /// Frames read between the last one at the screen being left and the first at the next screen,
    /// unless the motion went on unread (`movedUnread`): then the frames read are no count of it.
    static let minBetweenFrames = 2

    let distances: [Double]
    let newShares: [Double]
    let times: [TimeInterval]
    let gaps: [Double]
    /// The distance of the screen being left from the settled one.
    let span: Double
    /// The largest rise of `newShares` between two frames read at most `judgedGapMs` apart.
    let clearStep: (index: Int, share: Double, gapMs: Double)
    /// The largest rise across a longer gap that is under `unreadGapMs` or ends at `arrivedShare`.
    let unclearStep: (index: Int, share: Double, gapMs: Double)
    /// The larger of the two (reported).
    var biggestStep: (index: Int, share: Double, gapMs: Double) { unclearStep.share > clearStep.share ? unclearStep : clearStep }
    /// The step a hand-off is failed on: the larger of `clearStep` at `cutShare` or more and the largest
    /// longer-gap step that ends at `arrivedShare` from `cutShare` below, or brings the missed reads'
    /// share within `unreadGapMs`.
    let cut: (index: Int, share: Double, gapMs: Double)?
    /// The last frame showing 10% or less of the next screen, and the first within 4% of the settled
    /// screen after it.
    let leftAt: Int?
    let arrivedAt: Int?
    let betweenFrames: Int
    /// Between `leftAt` and `arrivedAt`, a step of `cutShare` or more across a gap over `unreadGapMs`
    /// that ends short of `arrivedShare`: the motion went on in the render server, unread. T48's
    /// returning account under Reduce Motion: 0 to 87% of Home across a 588 ms stall.
    let movedUnread: Bool
    /// Frames that show only the background color (no text, no controls), when neither screen does.
    let blankFrames: [Int]
    /// Frames after `arrivedAt` further than 4% (and 1.5) from the settled screen.
    let movedAfterArriving: [Int]
    /// How far `newShares` fell below its highest so far, from `leftAt` to `arrivedAt`: the next screen
    /// moving while it came in. A fade over a screen that holds still only adds to it (provider rows,
    /// sign-out, and every route under Reduce Motion: 0 in every run). T48: setup's first page was laid
    /// out above sign-in's keyboard and grew as the keyboard went down, 7 to 12% back under Reduce
    /// Motion. A slide is not judged by it: the email sheet's own large-text content passing over setup
    /// took up to 7% back with setup still.
    let receded: Double
    static let recededShare = 0.03

    init?(_ frames: [MeterFrame]) {
        guard frames.count >= 3, let old = frames.first?.pixels, let end = frames.last?.pixels else { return nil }
        let changed = old.differing(from: end)
        let distances = frames.map { $0.pixels.distance(end) }
        let span = distances[0]
        let scale = max(span, 0.001)
        let reach = max(old.distance(end, over: changed), 0.001)
        let newShares = frames.map { max(0, min(1, 1 - $0.pixels.distance(end, over: changed) / reach)) }
        var clear = (index: 0, share: 0.0, gapMs: 0.0), unclear = clear
        var unclearCut: (index: Int, share: Double, gapMs: Double)?
        for index in frames.indices.dropFirst() {
            let rise = newShares[index] - newShares[index - 1], gap = frames[index].gapMs
            if gap <= Self.judgedGapMs {
                if rise > clear.share { clear = (index, rise, gap) }
            } else if gap <= Self.unreadGapMs || newShares[index] >= Self.arrivedShare {
                if rise > unclear.share { unclear = (index, rise, gap) }
                let landed = newShares[index] >= Self.arrivedShare
                let missed = gap <= Self.oneMissedReadGapMs ? Self.missedReadCutShare : Self.twoMissedReadsCutShare
                if rise >= (landed ? Self.cutShare : missed), rise > (unclearCut?.share ?? 0) {
                    unclearCut = (index, rise, gap)
                }
            }
        }
        let firstArrived = distances.indices.first { distances[$0] <= 0.04 * scale }
        let left = newShares.indices.last { $0 < (firstArrived ?? frames.count) && newShares[$0] <= 0.1 }
        let arrived = left.flatMap { left in distances.indices.first { $0 > left && distances[$0] <= 0.04 * scale } }
        self.distances = distances
        self.newShares = newShares
        times = frames.map(\.t)
        gaps = frames.map(\.gapMs)
        self.span = span
        clearStep = clear
        unclearStep = unclear
        cut = clear.share >= Self.cutShare && clear.share >= (unclearCut?.share ?? 0) ? clear : unclearCut
        leftAt = left
        arrivedAt = arrived
        betweenFrames = left.flatMap { left in arrived.map { max(0, $0 - left - 1) } } ?? 0
        movedUnread = left.flatMap { left in
            arrived.map { arrived in
                ((left + 1)...arrived).contains {
                    frames[$0].gapMs > Self.unreadGapMs && newShares[$0] < Self.arrivedShare
                        && newShares[$0] - newShares[$0 - 1] >= Self.cutShare
                }
            }
        } ?? false
        blankFrames = old.isBlank || end.isBlank ? [] : frames.indices.filter { frames[$0].pixels.isBlank }
        movedAfterArriving = arrived.map { first in
            distances.indices.filter { $0 > first && distances[$0] > max(1.5, 0.04 * scale) }
        } ?? []
        receded = left.flatMap { left in
            arrived.map { arrived in
                var peak = 0.0, fall = 0.0
                for index in left...arrived {
                    peak = max(peak, newShares[index])
                    fall = max(fall, peak - newShares[index])
                }
                return fall
            }
        } ?? 0
    }

    var summary: String {
        let sorted = gaps.dropFirst().sorted()
        let gap = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        return String(format: "frames=%d gap_p50=%.0fms gap_max=%.0fms span=%.1f biggest=%.2f@%d(gap %.0fms) between=%d%@ left=%@ arrived=%@ blank=%d moved=%d receded=%.2f",
                      times.count, gap, sorted.last ?? 0, span, biggestStep.share, biggestStep.index, biggestStep.gapMs, betweenFrames,
                      movedUnread ? "(unread stall)" : "",
                      leftAt.map(String.init) ?? "-", arrivedAt.map(String.init) ?? "-", blankFrames.count, movedAfterArriving.count, receded)
    }
}

/// An image's RGB pixels, at its own size or scaled to `width`.
private struct HandoffPixels {
    let width: Int
    let height: Int
    let rgb: [UInt8]

    init?(_ image: UIImage, width target: Int? = nil) {
        guard let cg = image.cgImage, cg.width > 0 else { return nil }
        let width = target ?? cg.width, height = max(1, cg.height * width / cg.width)
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = data.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            rgb[i * 3] = data[i * 4]
            rgb[i * 3 + 1] = data[i * 4 + 1]
            rgb[i * 3 + 2] = data[i * 4 + 2]
        }
        self.rgb = rgb
    }

    /// The pixels whose colors differ clearly (a channel by more than 24) from `other`'s.
    func differing(from other: HandoffPixels) -> [Int] {
        guard rgb.count == other.rgb.count else { return [] }
        return (0..<(width * height)).filter { i in
            max(abs(Int(rgb[i * 3]) - Int(other.rgb[i * 3])), abs(Int(rgb[i * 3 + 1]) - Int(other.rgb[i * 3 + 1])),
                abs(Int(rgb[i * 3 + 2]) - Int(other.rgb[i * 3 + 2]))) > 24
        }
    }

    /// The mean difference of the color channels, 0 to 255, over all pixels or over `pixels`.
    func distance(_ other: HandoffPixels, over pixels: [Int]? = nil) -> Double {
        guard rgb.count == other.rgb.count, !rgb.isEmpty else { return 255 }
        var sum = 0, count = 0
        func add(_ i: Int) {
            sum += abs(Int(rgb[i * 3]) - Int(other.rgb[i * 3])) + abs(Int(rgb[i * 3 + 1]) - Int(other.rgb[i * 3 + 1]))
                + abs(Int(rgb[i * 3 + 2]) - Int(other.rgb[i * 3 + 2]))
            count += 3
        }
        if let pixels { pixels.forEach(add) } else { (0..<(width * height)).forEach(add) }
        return count == 0 ? 0 : Double(sum) / Double(count)
    }

    /// Under 1.5% of the pixels differ clearly from the most common color: the bare background (the
    /// status bar's few characters stay under it).
    var isBlank: Bool {
        var counts: [Int: Int] = [:]
        for i in 0..<(width * height) {
            let key = Int(rgb[i * 3] >> 3) << 10 | Int(rgb[i * 3 + 1] >> 3) << 5 | Int(rgb[i * 3 + 2] >> 3)
            counts[key, default: 0] += 1
        }
        guard let mode = counts.max(by: { $0.value < $1.value })?.key else { return true }
        let r = (mode >> 10 & 31) << 3 + 4, g = (mode >> 5 & 31) << 3 + 4, b = (mode & 31) << 3 + 4
        var ink = 0
        for i in 0..<(width * height) {
            let d = max(abs(Int(rgb[i * 3]) - r), abs(Int(rgb[i * 3 + 1]) - g), abs(Int(rgb[i * 3 + 2]) - b))
            if d > 24 { ink += 1 }
        }
        return Double(ink) / Double(width * height) < 0.015
    }
}
