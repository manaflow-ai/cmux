import XCTest

/// XCTest's own accessibility snapshots of a Feed with web-bodied (math) rows and live arrivals leave the app
/// holding at most `WebMarkdownRenderer.engineCap` web views: each live `WKWebView` is its own WebContent
/// process (about 13 MB).
///
/// Before the fix every snapshot asked UIKit for a prepared cell for every row; each math row's cell took a new
/// web view and kept it. On 2026-11-29 one FeedNewPillTapUITests run held 4,481 WebContent processes and 58 GB in
/// its simulator, and each query took 2 to 13 s.
final class FeedWebEngineCensusUITests: XCTestCase {
    static let bound = 16

    @MainActor
    func testFullSnapshotsWithLiveRowsHoldBoundedWebViews() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "300"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_LIVE"] = "3"
        app.launchEnvironment["CMUX_MOBILE_WEB_CENSUS"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"]
        app.launch()
        _ = feedChipsAfterSetup(app)
        let census = app.descendants(matching: .any)["feed.webCensus"]
        XCTAssertTrue(census.waitForExistence(timeout: 30), "no web census element (CMUX_MOBILE_WEB_CENSUS)")

        var peak = 0
        var lines: [String] = []
        var snapshotSeconds: [Double] = []
        for round in 0 ..< 6 {
            // Scroll a little (the Feed settles and its rows on screen render their math), then take a full
            // snapshot of the app, as every XCTest query does.
            app.swipeUp(velocity: .slow)
            app.swipeUp(velocity: .slow)
            let start = Date()
            _ = app.debugDescription
            let seconds = Date().timeIntervalSince(start)
            snapshotSeconds.append(seconds)
            // Two census ticks (0.5 s each) after the snapshot.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "census tick")], timeout: 1.2)
            let value = census.value as? String ?? ""
            let roundPeak = Self.number("peak", in: value) ?? -1
            peak = max(peak, roundPeak)
            let line = String(format: "WEBCENSUS round=%d snapshot_s=%.2f %@", round, seconds, value)
            print(line)
            lines.append(line)
        }
        let sorted = snapshotSeconds.sorted()
        let summary = String(format: "WEBCENSUS summary peak=%d snapshot_median_s=%.2f snapshot_max_s=%.2f", peak,
                             sorted[sorted.count / 2], sorted.last ?? 0)
        print(summary)
        lines.append(summary)
        let note = XCTAttachment(string: lines.joined(separator: "\n"))
        note.name = "web-census"
        note.lifetime = .keepAlways
        add(note)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "feed-after-snapshots"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertGreaterThanOrEqual(peak, 0, "the census never read a peak")
        XCTAssertLessThanOrEqual(peak, Self.bound, "web views alive at once peaked at \(peak) (bound \(Self.bound))\n\(lines.joined(separator: "\n"))")
    }

    static func number(_ key: String, in text: String) -> Int? {
        guard let range = text.range(of: "\(key)=") else { return nil }
        return Int(text[range.upperBound...].prefix { $0.isNumber })
    }
}
