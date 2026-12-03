import XCTest

/// XCTest's own accessibility snapshots of a Feed with web-bodied (math) rows and live arrivals leave the app
/// holding at most `WebMarkdownRenderer.engineCap` web views: each live `WKWebView` is its own WebContent
/// process (130 to 300 MB resident each in the simulator, summed over its processes).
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

        var peak = -1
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
            // The first census reading taken after the snapshot.
            let value = Self.reading(census, after: Self.number("tick", in: census.value as? String ?? "") ?? 0)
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
        XCTAssertFalse(lines.dropLast().contains { !$0.contains("peak=") }, "a round read no census:\n\(lines.joined(separator: "\n"))")
        XCTAssertLessThanOrEqual(peak, Self.bound, "web views alive at once peaked at \(peak) (bound \(Self.bound))\n\(lines.joined(separator: "\n"))")
    }

    /// A Feed of 5,000 events (every sixth a math body) flicked through fast, a snapshot every few flicks: the
    /// web views alive stay under the bound however far the Feed goes.
    @MainActor
    func testALongStressFeedHoldsBoundedWebViews() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "5000"
        app.launchEnvironment["CMUX_MOBILE_WEB_CENSUS"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"]
        app.launch()
        _ = feedChipsAfterSetup(app, timeout: 120)
        let census = app.descendants(matching: .any)["feed.webCensus"]
        XCTAssertTrue(census.waitForExistence(timeout: 60), "no web census element (CMUX_MOBILE_WEB_CENSUS)")
        var peak = -1
        var roundsHolding = 0
        var lines: [String] = []
        for round in 0 ..< 8 {
            for _ in 0 ..< 5 { app.swipeUp(velocity: .fast) }
            // The Feed settles: a reading with no row waiting for a web view. Then a full snapshot, and the
            // reading after it.
            _ = Self.reading(census, after: Self.number("tick", in: census.value as? String ?? "") ?? 0) { $0.contains(" waiting=0 ") }
            let start = Date()
            _ = app.debugDescription
            let seconds = Date().timeIntervalSince(start)
            let value = Self.reading(census, after: Self.number("tick", in: census.value as? String ?? "") ?? 0)
            peak = max(peak, Self.number("peak", in: value) ?? -1)
            if (Self.number("hosts", in: value) ?? 0) > 0 { roundsHolding += 1 }
            let line = String(format: "WEBCENSUS stress5000 round=%d snapshot_s=%.2f %@", round, seconds, value)
            print(line)
            lines.append(line)
        }
        let note = XCTAttachment(string: lines.joined(separator: "\n"))
        note.name = "web-census-5000"
        note.lifetime = .keepAlways
        add(note)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "feed-5000-after-flicks"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertFalse(lines.contains { !$0.contains("peak=") }, "a round read no census:\n\(lines.joined(separator: "\n"))")
        // About one event in six has a math body: a run in which no row ever held a web view could not tell a
        // bounded Feed from one whose rows never attach.
        XCTAssertGreaterThan(roundsHolding, 0, "no round had a row holding a web view:\n\(lines.joined(separator: "\n"))")
        XCTAssertLessThanOrEqual(peak, Self.bound, "web views alive at once peaked at \(peak) (bound \(Self.bound))\n\(lines.joined(separator: "\n"))")
    }

    /// FEED-15's RestAfterFling motion through the Feed's web rows, under live rows: four fast swipes to place the
    /// list, then twenty slow flings, each left 3 s to come to rest, the newest finished rows arriving on top. The
    /// web views alive stay under the bound the whole way. Before the fix, this scroll grew the simulator's
    /// WebContent processes without bound: FEED-15's diag run c436a380 reached 1,279 in six minutes (aws-m4pro-4,
    /// 2026-11-30). `liveHz`: FEED-15's feed-live rate (3 a second) and its pressure84 (12).
    @MainActor
    func testTwentyFlingsThroughWebRowsHoldBoundedWebViews() { flings(liveHz: 3) }

    @MainActor
    func testTwentyFlingsThroughWebRowsUnderPressureHoldBoundedWebViews() { flings(liveHz: 12) }

    @MainActor
    private func flings(liveHz: Int) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "300"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_LIVE"] = "\(liveHz)"
        app.launchEnvironment["CMUX_MOBILE_WEB_CENSUS"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-cmux-mobile-no-restore"]
        app.launch()
        _ = feedChipsAfterSetup(app)
        app.buttons["Finished"].firstMatch.tap()
        let census = app.descendants(matching: .any)["feed.webCensus"]
        XCTAssertTrue(census.waitForExistence(timeout: 30), "no web census element (CMUX_MOBILE_WEB_CENSUS)")
        for _ in 0 ..< 4 { app.swipeUp(velocity: .fast) }
        var lines: [String] = []
        let began = Date()
        for fling in 0 ..< 20 {
            app.swipeUp(velocity: .slow)
            Thread.sleep(forTimeInterval: 3)
            // Read every fifth fling only: each read is an XCTest query, and the flings, not the queries, are
            // what this case drives.
            guard fling % 5 == 4 else { continue }
            let value = Self.reading(census, after: Self.number("tick", in: census.value as? String ?? "") ?? 0)
            let line = String(format: "WEBCENSUS flings live=%d fling=%d t_s=%.0f %@", liveHz, fling + 1, Date().timeIntervalSince(began), value)
            print(line)
            lines.append(line)
        }
        let note = XCTAttachment(string: lines.joined(separator: "\n"))
        note.name = "web-census-flings-\(liveHz)"
        note.lifetime = .keepAlways
        add(note)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "feed-after-flings-\(liveHz)"
        shot.lifetime = .keepAlways
        add(shot)
        let peak = lines.compactMap { Self.number("peak", in: $0) }.max() ?? -1
        XCTAssertEqual(lines.count, 4, "a reading is missing:\n\(lines.joined(separator: "\n"))")
        XCTAssertFalse(lines.contains { !$0.contains("peak=") }, "a reading had no census:\n\(lines.joined(separator: "\n"))")
        XCTAssertGreaterThan(lines.compactMap { Self.number("created", in: $0) }.max() ?? 0, 0,
                             "no row ever took a web view:\n\(lines.joined(separator: "\n"))")
        XCTAssertLessThanOrEqual(peak, Self.bound, "web views alive at once peaked at \(peak) (bound \(Self.bound))\n\(lines.joined(separator: "\n"))")
    }

    /// The census's first reading numbered after `tick` that `accepts`, waiting for it as it comes (a reading every
    /// half second), at most 20 s; the last reading if none did.
    static func reading(_ census: XCUIElement, after tick: Int, accepts: @escaping (String) -> Bool = { _ in true }) -> String {
        let fresh = NSPredicate { object, _ in
            guard let value = (object as? XCUIElement)?.value as? String else { return false }
            return (number("tick", in: value) ?? 0) > tick && accepts(value)
        }
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: fresh, object: census)], timeout: 20)
        return census.value as? String ?? ""
    }

    static func number(_ key: String, in text: String) -> Int? {
        guard let range = text.range(of: "\(key)=") else { return nil }
        return Int(text[range.upperBound...].prefix { $0.isNumber })
    }
}
