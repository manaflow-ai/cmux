import XCTest

/// MEM-CAP evidence (PR #73376): a Feed of 3,000 events (more than the window holds, the rest on
/// disk), read deep, then back to the top by a status-bar tap and by the "N new" pill. After each
/// landing the chips' place is sampled for 3 s: how far the top slid once it had landed.
/// A measurement, run against the merge base and the head on the same host: it fails only when a
/// way back never reaches the top. Prints `MEMCAP-SLIDE` lines (the console output in the artifact).
final class FeedMemCapReturnUITests: XCTestCase {
    @MainActor
    func testReturnsToTheTopFromDeepHoldThere() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "3000"
        // Live events while the reader is deep: the pill counts them.
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_LIVE"] = "2"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"]
        app.launch()

        let all = feedChipsAfterSetup(app)
        let topFrame = all.frame
        var reached = 0
        for round in 0..<2 {
            deep(app, all, round: round)
            attach(app, "round\(round)-deep-before-statusbar")
            tapStatusBar(app)
            reached += measure(app, all, top: topFrame, label: "round=\(round) via=statusbar") ? 1 : 0
            attach(app, "round\(round)-after-statusbar")

            deep(app, all, round: round)
            let pill = app.buttons["feed.newPill"]
            if pill.waitForExistence(timeout: 30) {
                attach(app, "round\(round)-deep-before-pill")
                pill.tap()
                reached += measure(app, all, top: topFrame, label: "round=\(round) via=pill") ? 1 : 0
                attach(app, "round\(round)-after-pill")
            } else {
                print("MEMCAP-SLIDE round=\(round) via=pill landed=no-pill")
            }
        }
        XCTAssertGreaterThan(reached, 0, "no way back reached the top")
    }

    /// Far past the window: about 1,200 events at the stress rig's heights.
    @MainActor private func deep(_ app: XCUIApplication, _ all: XCUIElement, round: Int) {
        let t0 = Date()
        for _ in 0..<110 { app.swipeUp(velocity: .fast) }
        print("MEMCAP-DEEP round=\(round) swipes=110 seconds=\(Int(Date().timeIntervalSince(t0))) chipsHittable=\(all.isHittable)")
    }

    /// The status bar (SpringBoard's), as a person taps it: UIKit scrolls the list to the top.
    @MainActor private func tapStatusBar(_ app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let bar = springboard.statusBars.firstMatch
        if bar.exists, bar.isHittable {
            bar.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 12)).tap()
        }
    }

    /// Waits up to 60 s for the chips at their launch place, then samples them for 3 s.
    /// Prints the landing time and the largest distance from the launch place after landing.
    @MainActor private func measure(_ app: XCUIApplication, _ all: XCUIElement, top: CGRect, label: String) -> Bool {
        let t0 = Date()
        var landedAt: TimeInterval?
        while Date().timeIntervalSince(t0) < 60 {
            if all.exists, abs(all.frame.minY - top.minY) < 1 {
                landedAt = Date().timeIntervalSince(t0)
                break
            }
            usleep(100_000)
        }
        guard let landedAt else {
            let y = all.exists ? "\(Int(all.frame.minY))" : "gone"
            print("MEMCAP-SLIDE \(label) landed=no chipsY=\(y) topY=\(Int(top.minY))")
            return false
        }
        var samples: [Double] = []
        let s0 = Date()
        while Date().timeIntervalSince(s0) < 3 {
            samples.append(all.exists ? Double(all.frame.minY - top.minY) : .infinity)
            usleep(100_000)
        }
        let worst = samples.map(abs).max() ?? 0
        let shown = samples.map { $0.isFinite ? String(format: "%.0f", $0) : "gone" }.joined(separator: ",")
        print("MEMCAP-SLIDE \(label) landed=\(String(format: "%.1f", landedAt))s maxSlide=\(worst.isFinite ? String(format: "%.1f", worst) : "gone")pt samples=[\(shown)]")
        return true
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
