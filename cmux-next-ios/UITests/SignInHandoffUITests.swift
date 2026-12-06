import UIKit
import XCTest

/// T48 (Aziz, 2026-12-05): "the transition from any login screen to onboarding should be smoother",
/// then "code success to onboarding had no transition for me". Every way into the signed-in app and
/// back out, with the mock account (DEBUG `CMUX_MOBILE_MOCK_AUTH`, signed out by `CMUX_MOBILE_CLEAR_AUTH`,
/// each email step taking `CMUX_MOBILE_MOCK_AUTH_DELAY` as a network round trip would):
///
/// - email: the code step's last character verifies, and setup opens (default and accessibility text);
/// - a provider row (Google; Apple and GitHub end in the same `CmuxMobileAuthModel.signIn(with:)`);
/// - a returning account (setup done) by email and by provider, into Home;
/// - sign-out from Settings, back to Welcome.
///
/// The screen is read as often as the simulator gives a screenshot (about one display frame in four)
/// from just before the sign-in completes until the next screen has settled, and each read is measured
/// against the settled screen (`HandoffReads`). A hand-off moves the screen from one to the other: no
/// read jumps most of the way at once (a cut: the email sheet fully up in one read, Setup fully there
/// in the next), no read is the bare background, the old screen's controls are gone once the new one's
/// are there, and the screen that arrives does not move after it settles. Light and dark. Run it with
/// the step's `video` for the 60 fps recording, and with `reducemotion=1` for Reduce Motion.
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

    @MainActor func testProviderHandsOffToHomeForAReturningAccount() {
        providerRoute("light", setupDone: true)
    }

    @MainActor func testSignOutHandsBackToWelcome() {
        for look in ["light", "dark"] { signOutRoute(look) }
    }

    /// PROTOTYPE (T48, removed before landing): each hand-off style side by side.
    @MainActor func testPrototypeStyles() {
        for under in ["cut", "fade"] { emailRoute("light", setupDone: false, style: "fade,\(under)") }
        for open in ["fade", "push", "zoom"] { providerRoute("light", setupDone: false, style: "\(open),cut") }
    }

    // MARK: Routes

    @MainActor private func emailRoute(_ look: String, setupDone: Bool, largeType: Bool = false, style: String? = nil) {
        let name = "email\(setupDone ? "-returning" : "")\(largeType ? "-ax" : "")-\(look)\(style.map { "-" + $0.replacingOccurrences(of: ",", with: "-") } ?? "")"
        let app = launch(look, signedIn: false, setupDone: setupDone, largeType: largeType,
                         extra: ["-cmux-mobile-email", "aziz@cmux.dev"] + (style.map { ["-cmux-mobile-handoff-style", $0] } ?? []))
        defer { app.terminate() }
        let checkEmail = app.staticTexts["Check your email"]
        XCTAssertTrue(checkEmail.waitForExistence(timeout: 40), "\(name): the code step\n\(app.debugDescription)")
        let field = app.textFields["Code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(name): the code field\n\(app.debugDescription)")
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        // A fresh simulator covers its first letter keyboard with the "slide to type" tip.
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 1.5) { tip.tap() }
        field.typeText("42424")
        pause(1.2)
        mark("\(name): the code's last character")
        let reads = readScreen(for: 2.8) { field.typeText("2") }
        let arrived = setupDone ? app.tabBars.firstMatch : app.buttons["setup.intro.continue"]
        XCTAssertTrue(arrived.waitForExistence(timeout: 10), "\(name): signed in, \(setupDone ? "Home" : "setup")\n\(app.debugDescription)")
        XCTAssertFalse(checkEmail.exists, "\(name): the code step is gone once \(setupDone ? "Home" : "setup") is there")
        XCTAssertFalse(app.buttons["Continue with email"].exists, "\(name): Welcome is gone once \(setupDone ? "Home" : "setup") is there")
        judge(name, reads: reads, app: app, arrived: arrived, still: !setupDone)
    }

    @MainActor private func providerRoute(_ look: String, setupDone: Bool, style: String? = nil) {
        let name = "provider\(setupDone ? "-returning" : "")-\(look)\(style.map { "-" + $0.replacingOccurrences(of: ",", with: "-") } ?? "")"
        let app = launch(look, signedIn: false, setupDone: setupDone, extra: style.map { ["-cmux-mobile-handoff-style", $0] } ?? [])
        defer { app.terminate() }
        let google = app.buttons["Continue with Google"]
        XCTAssertTrue(google.waitForExistence(timeout: 40), "\(name): Welcome\n\(app.debugDescription)")
        pause(3.5)  // the welcome's intro settles
        mark("\(name): Continue with Google")
        let reads = readScreen(for: 2.2) { google.tap() }
        let arrived = setupDone ? app.tabBars.firstMatch : app.buttons["setup.intro.continue"]
        XCTAssertTrue(arrived.waitForExistence(timeout: 10), "\(name): signed in\n\(app.debugDescription)")
        XCTAssertFalse(google.exists, "\(name): Welcome is gone once the next screen is there")
        judge(name, reads: reads, app: app, arrived: arrived, still: !setupDone)
    }

    @MainActor private func signOutRoute(_ look: String, style: String? = nil) {
        let name = "sign-out-\(look)\(style.map { "-" + $0.replacingOccurrences(of: ",", with: "-") } ?? "")"
        let app = launch(look, signedIn: true, setupDone: true,
                         extra: ["-cmux-mobile-tab", "settings"] + (style.map { ["-cmux-mobile-handoff-style", $0] } ?? []))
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
        let reads = readScreen(for: 2.2) { confirm.tap() }
        let welcome = app.buttons["Continue with email"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10), "\(name): Welcome\n\(app.debugDescription)")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "\(name): Home is gone once Welcome is there")
        judge(name, reads: reads, app: app, arrived: welcome, still: true)
    }

    // MARK: Judging

    /// Reads the screen after the hand-off has settled and judges every read (see the class comment).
    /// `still`: the screen that arrives has nothing moving of its own (setup's first page, Welcome),
    /// so it must not change at all once settled; Home's mock content may.
    @MainActor private func judge(_ name: String, reads: [ScreenRead], app: XCUIApplication, arrived: XCUIElement, still: Bool) {
        pause(0.8)
        let frame = arrived.frame
        let settled = XCUIScreen.main.screenshot()
        pause(1.2)
        let later = XCUIScreen.main.screenshot()
        XCTAssertEqual(arrived.frame.minY, frame.minY, accuracy: 0.5, "\(name): the arriving screen's control stays put")
        XCTAssertEqual(arrived.frame.minX, frame.minX, accuracy: 0.5, "\(name): the arriving screen's control stays put")
        guard let verdict = HandoffReads(reads: reads, settled: settled.image, later: later.image) else {
            return XCTFail("\(name): no screen reads to judge")
        }
        print("T48-HANDOFF \(name) \(verdict.summary)")
        attach(name, reads: reads, verdict: verdict, settled: settled)
        XCTAssertGreaterThan(verdict.span, 6, "\(name): the screens before and after differ (\(verdict.summary))")
        XCTAssertTrue(verdict.blankReads.isEmpty, "\(name): a read showed only the background: \(verdict.blankReads) (\(verdict.summary))")
        XCTAssertLessThan(verdict.biggestStep.fraction, HandoffReads.cutFraction,
                          "\(name): the screen jumped \(Int(verdict.biggestStep.fraction * 100))% of the way between two reads \(Int(verdict.biggestStep.gap * 1000)) ms apart: a cut, not a transition (\(verdict.summary))")
        XCTAssertGreaterThanOrEqual(verdict.betweenReads, 1,
                                    "\(name): no read between the old screen and the new one (\(verdict.summary))")
        if still {
            XCTAssertLessThan(verdict.drift, 1.0, "\(name): the screen changed after it settled (\(verdict.summary))")
            XCTAssertTrue(verdict.movedAfterArriving.isEmpty,
                          "\(name): the screen moved after it arrived: reads \(verdict.movedAfterArriving) (\(verdict.summary))")
        }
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
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH_DELAY"] = "1.2"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", setupDone ? "YES" : "NO",
                                "-cmuxMobile.settings.appearance", look]
        if largeType { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launchArguments += extra
        app.launch()
        return app
    }

    /// Screenshots as fast as the simulator gives them: one before `action`, then for `seconds` after it.
    @MainActor private func readScreen(for seconds: TimeInterval, _ action: () -> Void) -> [ScreenRead] {
        let start = Date()
        var reads = [ScreenRead(time: 0, shot: XCUIScreen.main.screenshot())]
        action()
        while Date().timeIntervalSince(start) < seconds {
            let shot = XCUIScreen.main.screenshot()
            reads.append(ScreenRead(time: Date().timeIntervalSince(start), shot: shot))
        }
        return reads
    }

    /// The reads from just before the screen started to change to just after it arrived, and the settled screen.
    @MainActor private func attach(_ name: String, reads: [ScreenRead], verdict: HandoffReads, settled: XCUIScreenshot) {
        let first = max(0, (verdict.leftAt ?? 0) - 1)
        let last = min(reads.count - 1, (verdict.arrivedAt ?? reads.count - 1) + 1)
        for index in first...last where index - first < 14 {
            let shot = XCTAttachment(screenshot: reads[index].shot, quality: .medium)
            shot.name = String(format: "handoff~%@~%02d~t%04dms~d%03d", name, index, Int(reads[index].time * 1000),
                               Int(verdict.distances[index] / max(verdict.span, 0.001) * 100))
            shot.lifetime = .keepAlways
            add(shot)
        }
        let end = XCTAttachment(screenshot: settled, quality: .medium)
        end.name = "handoff~\(name)~settled"
        end.lifetime = .keepAlways
        add(end)
    }

    /// A named moment, for cutting the run's recording: the attachment's timestamp is when it happened.
    @MainActor private func mark(_ step: String) {
        print("T48-MARK \(String(format: "%.3f", Date().timeIntervalSince1970)) \(step)")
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

/// One screenshot and when it was taken, in seconds from the read's start.
struct ScreenRead {
    let time: TimeInterval
    let shot: XCUIScreenshot
}

/// The reads of a hand-off, each measured against the settled screen as the mean difference of their
/// colors (0 to 255) at a tenth of the size. A crossfade or a slide changes that distance a little at a
/// time; a cut changes it all at once.
struct HandoffReads {
    /// A step between two reads larger than this share of the whole change is a cut. A sheet's
    /// slide read every 80 ms moves up to about two thirds of the way between two reads; a cut
    /// moves all of it.
    static let cutFraction = 0.8
    /// Distance to the settled screen of every read.
    let distances: [Double]
    let times: [TimeInterval]
    /// The largest distance: the screen before the hand-off.
    let span: Double
    /// The largest change between two reads in a row, as a share of `span`, and the time between them.
    let biggestStep: (index: Int, fraction: Double, gap: TimeInterval)
    /// Reads after the last one at the old screen and before the first one at the new screen.
    let betweenReads: Int
    /// The last read still at the old screen (90% of the way or more) and the first at the new one (within 4%).
    let leftAt: Int?
    let arrivedAt: Int?
    /// Reads that show only the background color (no text, no controls).
    let blankReads: [Int]
    /// Reads after `arrivedAt` that are further than 4% (and 1.5) from the settled screen.
    let movedAfterArriving: [Int]
    /// Settled to 1.2 s later.
    let drift: Double

    init?(reads: [ScreenRead], settled: UIImage, later: UIImage) {
        guard let end = Thumb(settled), let after = Thumb(later) else { return nil }
        let thumbs = reads.compactMap { Thumb($0.shot.image) }
        guard thumbs.count == reads.count, !thumbs.isEmpty else { return nil }
        let times = reads.map(\.time)
        let distances = thumbs.map { $0.distance(end) }
        let span = distances.max() ?? 0
        let scale = max(span, 0.001)
        var biggest = (index: 0, fraction: 0.0, gap: 0.0)
        for index in distances.indices.dropFirst() {
            let fraction = abs(distances[index] - distances[index - 1]) / scale
            if fraction > biggest.fraction { biggest = (index, fraction, times[index] - times[index - 1]) }
        }
        let arrived = distances.firstIndex { $0 <= 0.04 * scale }
        self.times = times
        self.distances = distances
        self.span = span
        biggestStep = biggest
        let left = distances.indices.last { $0 < (arrived ?? distances.count) && distances[$0] >= 0.9 * scale }
        arrivedAt = arrived
        leftAt = left
        betweenReads = left.flatMap { left in arrived.map { max(0, $0 - left - 1) } } ?? 0
        blankReads = thumbs.indices.filter { thumbs[$0].isBlank }
        movedAfterArriving = arrived.map { first in
            distances.indices.filter { $0 > first && distances[$0] > max(1.5, 0.04 * scale) }
        } ?? []
        drift = end.distance(after)
    }

    var summary: String {
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }.sorted()
        let gap = gaps.isEmpty ? 0 : gaps[gaps.count / 2]
        let shares = zip(times, distances).map { String(format: "%d:%.0f", Int($0 * 1000), $1 / max(span, 0.001) * 100) }
        return String(format: "reads=%d gap_p50=%dms span=%.1f biggest=%.2f@%d(gap %dms) between=%d left=%@ arrived=%@ blank=%d moved=%d drift=%.2f d=[%@]",
                      times.count, Int(gap * 1000), span, biggestStep.fraction, biggestStep.index, Int(biggestStep.gap * 1000),
                      betweenReads, leftAt.map(String.init) ?? "-", arrivedAt.map(String.init) ?? "-", blankReads.count,
                      movedAfterArriving.count, drift, shares.joined(separator: " "))
    }
}

/// A screenshot at a tenth of its width, RGB.
struct Thumb {
    static let width = 118
    let pixels: [UInt8]

    init?(_ image: UIImage) {
        guard let cg = image.cgImage, cg.width > 0 else { return nil }
        let width = Self.width, height = max(1, cg.height * Self.width / cg.width)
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
        pixels = data
    }

    /// The mean difference of the color channels, 0 to 255.
    func distance(_ other: Thumb) -> Double {
        guard pixels.count == other.pixels.count, !pixels.isEmpty else { return 255 }
        var sum = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            sum += abs(Int(pixels[index]) - Int(other.pixels[index]))
            sum += abs(Int(pixels[index + 1]) - Int(other.pixels[index + 1]))
            sum += abs(Int(pixels[index + 2]) - Int(other.pixels[index + 2]))
        }
        return Double(sum) / Double(pixels.count / 4 * 3)
    }

    /// Under 1.5% of the pixels differ clearly from the most common color: the bare background (the
    /// status bar's few characters stay under it).
    var isBlank: Bool {
        var counts: [Int: Int] = [:]
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let key = Int(pixels[index] >> 3) << 10 | Int(pixels[index + 1] >> 3) << 5 | Int(pixels[index + 2] >> 3)
            counts[key, default: 0] += 1
        }
        guard let mode = counts.max(by: { $0.value < $1.value })?.key else { return true }
        let r = (mode >> 10 & 31) << 3 + 4, g = (mode >> 5 & 31) << 3 + 4, b = (mode & 31) << 3 + 4
        var ink = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let d = max(abs(Int(pixels[index]) - r), abs(Int(pixels[index + 1]) - g), abs(Int(pixels[index + 2]) - b))
            if d > 24 { ink += 1 }
        }
        return Double(ink) / Double(pixels.count / 4) < 0.015
    }
}
