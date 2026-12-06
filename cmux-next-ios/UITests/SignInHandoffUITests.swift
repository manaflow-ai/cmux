import UIKit
import XCTest

/// T48 (Aziz, 2026-12-05): "the transition from any login screen to onboarding should be smoother",
/// then "code success to onboarding had no transition for me". Every way into the signed-in app and
/// back out, with the mock account (DEBUG `CMUX_MOBILE_MOCK_AUTH`, signed out by `CMUX_MOBILE_CLEAR_AUTH`,
/// each sign-in taking `CMUX_MOBILE_MOCK_AUTH_DELAY` as a network round trip would):
///
/// - email: the code step's last character verifies, and setup opens (default and accessibility text);
/// - a provider row (Google; Apple and GitHub end in the same `CmuxMobileAuthModel.signIn(with:)`);
/// - a returning account (setup done) by email and by provider, into Home;
/// - sign-out from Settings, back to Welcome.
///
/// The app reads its window at every display frame from the update that changes its screen until the
/// next one has settled (`-cmux-mobile-handoff-meter`, `HandoffMeter`), and the test judges those
/// frames (`HandoffFrames`): the next screen comes over several frames, never in one (a cut: the
/// email sheet fully up in one frame, setup in the next); no frame is the bare background; the screen
/// that arrives does not move once it is there. A screenshot loop read one frame in five, which cannot
/// tell a sheet that vanished from one that slid away fast. Light and dark. The run's `video` films
/// it; `reducemotion=1` runs it with Reduce Motion. A host that starves the app's main thread gives
/// frames that cannot show the motion: the route is tried again, and skipped with that reason if no
/// try gives a verdict (failed instead if a try read a step it could not clear, `HandoffFrames.unclear`).
final class SignInHandoffUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    /// Routes whose every try ran on a host that starved the app's main thread (`HandoffFrames.starved`).
    private var starvedRoutes: [String] = []
    /// Per route, the last try that read a step it could not clear (`HandoffFrames.unclear`).
    private var unclearReads: [String: String] = [:]

    /// Email code to setup: Aziz's route.
    @MainActor func testEmailCodeHandsOffToSetup() throws {
        for look in ["light", "dark"] { emailRoute(look, setupDone: false) }
        try skipIfStarved()
    }

    @MainActor func testEmailCodeHandsOffToSetupAtAccessibilityText() throws {
        emailRoute("light", setupDone: false, largeType: true)
        try skipIfStarved()
    }

    /// An account that finished setup before (on this phone) goes straight to Home.
    @MainActor func testEmailCodeHandsOffToHomeForAReturningAccount() throws {
        emailRoute("dark", setupDone: true)
        try skipIfStarved()
    }

    @MainActor func testProviderHandsOffToSetup() throws {
        for look in ["light", "dark"] { providerRoute(look, setupDone: false) }
        try skipIfStarved()
    }

    @MainActor func testProviderHandsOffToHomeForAReturningAccount() throws {
        providerRoute("light", setupDone: true)
        try skipIfStarved()
    }

    @MainActor func testSignOutHandsBackToWelcome() throws {
        for look in ["light", "dark"] { signOutRoute(look) }
        try skipIfStarved()
    }

    /// A route is tried again when its frames came from a starved main thread, which cannot show the
    /// motion (the render server runs it unread), or read a step they cannot clear
    /// (`HandoffFrames.unclear`); its last try is judged as read. A route whose every try was starved
    /// has no verdict, and the test is skipped with that reason rather than passed or failed; if one
    /// of its tries read an unclear step, that step fails it.
    private static let tries = 3

    @MainActor private func retrying(_ name: String, _ route: @MainActor (_ attempt: Int) -> Bool) {
        for attempt in 1...Self.tries where route(attempt) { return }
        if let summary = unclearReads[name] {
            XCTFail("\(name): a try read a step of \(Int(HandoffFrames.cutShare * 100))% or more of the next screen across a gap, and no later try gave a verdict (\(summary))")
        } else {
            starvedRoutes.append(name)
        }
    }

    @MainActor private func skipIfStarved() throws {
        guard !starvedRoutes.isEmpty else { return }
        throw XCTSkip("no verdict for \(starvedRoutes.joined(separator: ", ")): the host starved the app's main thread on \(Self.tries) tries (a gap over \(Int(HandoffFrames.starvedGapMs)) ms, or under \(HandoffFrames.minFrames) frames read in the meter's run)")
    }

    // MARK: Routes

    @MainActor private func emailRoute(_ look: String, setupDone: Bool, largeType: Bool = false) {
        let name = "email\(setupDone ? "-returning" : "")\(largeType ? "-ax" : "")-\(look)"
        retrying(name) { attempt in
            let app = launch(look, signedIn: false, setupDone: setupDone, largeType: largeType, extra: ["-cmux-mobile-email", "someone@example.com"])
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
            let arrived = setupDone ? app.tabBars.firstMatch : app.buttons["setup.intro.continue"]
            let frames = meterFrames(app, name)
            XCTAssertTrue(arrived.waitForExistence(timeout: 10), "\(name): signed in, \(setupDone ? "Home" : "setup")\n\(app.debugDescription)")
            XCTAssertFalse(checkEmail.exists, "\(name): the code step is gone once \(setupDone ? "Home" : "setup") is there")
            XCTAssertFalse(app.buttons["Continue with email"].exists, "\(name): Welcome is gone once \(setupDone ? "Home" : "setup") is there")
            return judge(name, attempt: attempt, frames: frames, app: app, arrived: arrived, still: !setupDone)
        }
    }

    @MainActor private func providerRoute(_ look: String, setupDone: Bool) {
        let name = "provider\(setupDone ? "-returning" : "")-\(look)"
        retrying(name) { attempt in
            let app = launch(look, signedIn: false, setupDone: setupDone)
            defer { app.terminate() }
            let google = app.buttons["Continue with Google"]
            XCTAssertTrue(google.waitForExistence(timeout: 40), "\(name): Welcome\n\(app.debugDescription)")
            pause(3.5)  // the welcome's intro settles
            mark("\(name): Continue with Google")
            google.tap()
            let arrived = setupDone ? app.tabBars.firstMatch : app.buttons["setup.intro.continue"]
            let frames = meterFrames(app, name)
            XCTAssertTrue(arrived.waitForExistence(timeout: 10), "\(name): signed in\n\(app.debugDescription)")
            XCTAssertFalse(google.exists, "\(name): Welcome is gone once the next screen is there")
            return judge(name, attempt: attempt, frames: frames, app: app, arrived: arrived, still: !setupDone)
        }
    }

    @MainActor private func signOutRoute(_ look: String) {
        let name = "sign-out-\(look)"
        retrying(name) { attempt in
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
            let frames = meterFrames(app, name)
            XCTAssertTrue(welcome.waitForExistence(timeout: 10), "\(name): Welcome\n\(app.debugDescription)")
            XCTAssertFalse(app.tabBars.firstMatch.exists, "\(name): Home is gone once Welcome is there")
            return judge(name, attempt: attempt, frames: frames, app: app, arrived: welcome, still: true)
        }
    }

    // MARK: Judging

    /// Judges the meter's frames (see the class comment), and that the arrived screen stays put after.
    /// `still`: the screen that arrives has nothing moving of its own (setup's first page, Welcome),
    /// so it must not change once settled; Home's mock content may.
    /// Returns false, with nothing asserted, when the try has no verdict and the route is tried again:
    /// its frames came from a starved main thread, or read an unclear step before the last try. A cut
    /// read between two frames in a row, or a frame of bare background, is a verdict on any try.
    @MainActor private func judge(_ name: String, attempt: Int, frames: [MeterFrame]?, app: XCUIApplication, arrived: XCUIElement,
                                  still: Bool) -> Bool {
        pause(0.5)
        let frame = arrived.frame
        let settled = XCUIScreen.main.screenshot()
        pause(1.2)
        let later = XCUIScreen.main.screenshot()
        let moved = (x: arrived.frame.minX - frame.minX, y: arrived.frame.minY - frame.minY)
        var changed: Double?
        if still, let a = HandoffPixels(settled.image, width: 118), let b = HandoffPixels(later.image, width: 118) {
            changed = a.distance(b)
        }
        let verdict: HandoffFrames? = frames.flatMap { HandoffFrames($0) }
        if let frames, !(verdict?.clearlyFails ?? false) {
            if verdict?.starved ?? (frames.count < HandoffFrames.minFrames) {
                print("T48-HANDOFF \(name) starved (try \(attempt) of \(Self.tries)): \(verdict?.summary ?? "\(frames.count) frames read")")
                if let verdict { attach("\(name)-starved\(attempt)", frames: frames, verdict: verdict) }
                return false
            }
            if let verdict, verdict.unclear, attempt < Self.tries {
                print("T48-HANDOFF \(name) unclear (try \(attempt) of \(Self.tries)) \(verdict.summary)")
                attach("\(name)-unclear\(attempt)", frames: frames, verdict: verdict)
                unclearReads[name] = verdict.summary
                return false
            }
        }
        XCTAssertEqual(moved.y, 0, accuracy: 0.5, "\(name): the arriving screen's control stays put")
        XCTAssertEqual(moved.x, 0, accuracy: 0.5, "\(name): the arriving screen's control stays put")
        if let changed { XCTAssertLessThan(changed, 1.0, "\(name): the screen changed after it settled") }
        guard let frames else { return true }
        guard let verdict else {
            XCTFail("\(name): the meter's frames could not be read (\(frames.count))")
            return true
        }
        print("T48-HANDOFF \(name) \(verdict.summary)")
        attach(name, frames: frames, verdict: verdict)
        XCTAssertGreaterThan(verdict.span, 6, "\(name): the screens before and after differ (\(verdict.summary))")
        XCTAssertNotNil(verdict.arrivedAt, "\(name): the next screen settled within the meter's run (\(verdict.summary))")
        XCTAssertTrue(verdict.blankFrames.isEmpty,
                      "\(name): \(verdict.blankFrames.count) frames showed only the background: \(verdict.blankFrames) (\(verdict.summary))")
        XCTAssertLessThan(verdict.biggestStep.share, HandoffFrames.cutShare,
                          "\(name): \(Int(verdict.biggestStep.share * 100))% of the next screen came between frame \(verdict.biggestStep.index - 1) and frame \(verdict.biggestStep.index), \(Int(verdict.biggestStep.gapMs)) ms apart: a cut, not a transition (\(verdict.summary))")
        if !verdict.movedUnread {
            XCTAssertGreaterThanOrEqual(verdict.betweenFrames, HandoffFrames.minBetweenFrames,
                                        "\(name): \(verdict.betweenFrames) frames between the screen being left and the next one (\(verdict.summary))")
        }
        if still {
            XCTAssertTrue(verdict.movedAfterArriving.isEmpty,
                          "\(name): the screen moved after it arrived: frames \(verdict.movedAfterArriving) (\(verdict.summary))")
        }
        return true
    }

    // MARK: Helpers

    @MainActor private func launch(_ look: String, signedIn: Bool, setupDone: Bool, largeType: Bool = false,
                                   extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if !signedIn { app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1" }
        // The code's check and a provider's sign-in take as long as a network round trip would, so
        // their spinners show, and the action that starts them has returned before they end.
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH_DELAY"] = String(Self.mockDelay)
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmux-mobile-handoff-meter",
                                "-cmuxMobile.setupComplete", setupDone ? "YES" : "NO",
                                "-cmuxMobile.settings.appearance", look]
        if largeType { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launchArguments += extra
        app.launch()
        return app
    }

    /// The mock account's round trip (`CMUX_MOBILE_MOCK_AUTH_DELAY`) and the meter's run (`HandoffMeter.duration`).
    private static let mockDelay: TimeInterval = 1.2
    private static let meterSeconds: TimeInterval = 2.0

    /// The meter's frames of the hand-off, once its run has ended (`HandoffMeter`'s probe says `done=1`).
    /// The round trip and the meter's run pass first with no query to the app: a query snapshots the
    /// app's accessibility tree on its main thread, where the meter reads its frames, and a stall over
    /// the end of a fade would read as a cut.
    @MainActor private func meterFrames(_ app: XCUIApplication, _ name: String) -> [MeterFrame]? {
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
            frames.append(MeterFrame(t: t, gapMs: fields["gap"].flatMap(Double.init) ?? 0, image: image, pixels: pixels))
        }
        // A frame missing from the meter's own index is the meter's fault, not the host's: no retry.
        XCTAssertTrue(unreadable.isEmpty, "\(name): \(unreadable.count) of the meter's frames are not readable: \(unreadable.prefix(3))")
        return frames
    }

    /// The frames from just before the screen started to change to just after it arrived, as one
    /// picture, and every frame's measures as text.
    @MainActor private func attach(_ name: String, frames: [MeterFrame], verdict: HandoffFrames) {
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
                let bad = verdict.blankFrames.contains(index) || (index == verdict.biggestStep.index && verdict.biggestStep.share >= HandoffFrames.cutShare)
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
            String(format: "#%d t=%.4f gap=%.1f next=%.3f to-go=%.3f%@", $0, frames[$0].t, frames[$0].gapMs, verdict.newShares[$0],
                   verdict.distances[$0] / max(verdict.span, 0.001), verdict.blankFrames.contains($0) ? " BLANK" : "")
        }.joined(separator: "\n"))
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
/// frame before, and its pixels.
private struct MeterFrame {
    let t: TimeInterval
    let gapMs: Double
    let image: UIImage
    let pixels: HandoffPixels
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
    /// `cutShare` between them is a cut on any try (`clearStep`). Every cut on the base came between
    /// two frames 17 ms apart, or across a stall into the settled screen. The meter reads every
    /// display frame at the median; a frame is missed now and then.
    static let judgedGapMs = 25.0
    /// Across a longer gap the motion went on unread, and a step of `cutShare` cannot be told from a
    /// cut when the gap is under three display frames or the step ends on the next screen
    /// (`arrivedShare`): `unclearStep`, tried again and judged as a cut on the last try. Reduce
    /// Motion's `snap` crossfade (0.25 s) once brought 59% across a 39 ms gap, then 76, 84, 90%.
    /// Across a longer stall that ends short of the next screen (the main thread held: Home's first
    /// build, 0.5 to 0.7 s on a loaded fleet host) the frames show the motion was still going:
    /// `movedUnread`. T48's returning account: 54% across a 647 ms gap, the sheet two thirds of the
    /// way down and sliding in that frame (the recording shows the slide over 16 frames).
    static let unreadGapMs = 50.0
    static let arrivedShare = 0.9
    /// A main thread held over a second, or under this many frames read in the meter's 2 s run: the host
    /// starved the app (seen at a load average near 550: 3 frames in 2 s), and the frames cannot show the
    /// motion. Home's first build holds it 0.45 to 0.8 s on a busy host; base runs read 65 frames or more.
    static let starvedGapMs = 1000.0
    static let minFrames = 40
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
    /// The larger of the two: the step a judged try is failed on.
    var biggestStep: (index: Int, share: Double, gapMs: Double) { unclearStep.share > clearStep.share ? unclearStep : clearStep }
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

    init?(_ frames: [MeterFrame]) {
        guard frames.count >= 3, let old = frames.first?.pixels, let end = frames.last?.pixels else { return nil }
        let changed = old.differing(from: end)
        let distances = frames.map { $0.pixels.distance(end) }
        let span = distances[0]
        let scale = max(span, 0.001)
        let reach = max(old.distance(end, over: changed), 0.001)
        let newShares = frames.map { max(0, min(1, 1 - $0.pixels.distance(end, over: changed) / reach)) }
        var clear = (index: 0, share: 0.0, gapMs: 0.0), unclear = clear
        for index in frames.indices.dropFirst() {
            let rise = newShares[index] - newShares[index - 1], gap = frames[index].gapMs
            if gap <= Self.judgedGapMs {
                if rise > clear.share { clear = (index, rise, gap) }
            } else if gap <= Self.unreadGapMs || newShares[index] >= Self.arrivedShare {
                if rise > unclear.share { unclear = (index, rise, gap) }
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
    }

    var starved: Bool { times.count < Self.minFrames || (gaps.max() ?? 0) > Self.starvedGapMs }

    /// A cut between two frames read in a row, or a frame of bare background: a failure on any try.
    var clearlyFails: Bool { clearStep.share >= Self.cutShare || !blankFrames.isEmpty }

    /// Nothing clearly fails, but `unclearStep` is a cut or the end of a motion the render server ran
    /// unread; the frames cannot tell which. T48's returning account under Reduce Motion: 45% of Home
    /// after a 495 ms stall, 99% 192 ms later.
    var unclear: Bool { !clearlyFails && unclearStep.share >= Self.cutShare }

    var summary: String {
        let sorted = gaps.dropFirst().sorted()
        let gap = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        return String(format: "frames=%d gap_p50=%.0fms gap_max=%.0fms span=%.1f biggest=%.2f@%d(gap %.0fms) between=%d%@ left=%@ arrived=%@ blank=%d moved=%d",
                      times.count, gap, sorted.last ?? 0, span, biggestStep.share, biggestStep.index, biggestStep.gapMs, betweenFrames,
                      movedUnread ? "(unread stall)" : "",
                      leftAt.map(String.init) ?? "-", arrivedAt.map(String.init) ?? "-", blankFrames.count, movedAfterArriving.count)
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
