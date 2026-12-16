import XCTest

/// The Workspaces volatility bench (cmux-next-ios/verify/volatility/README.md): the list under many
/// coding agents at once, each case a deterministic replayed Mac (`WorkspacesVolatility`: steady,
/// heavy and burst, at 545 and 5,000 workspaces) or the stress-mock fleet, while the app's
/// `WorkspacesVolatilityRig` parks the reader mid-list, scrolls, flings both ways and folds and opens
/// groups, then this test's real finger holds the list and flings it.
///
/// The app measures every display frame (stale and placeholder frames, viewport drift parked and
/// scrolling, receive → display latency, structure changes without animation, value changes with
/// animation, hitches, applies, memory, disk) and gives one JSON result. Each case keeps it as a
/// `VOLATILITY-<case>` attachment and a `VOLATILITY <case> <json>` line; run the suite with `video`
/// (cmux-next-ios-sim.sh test ui=WorkspacesVolatilityUITests video) for the recording, and
/// verify/volatility/summarize.py for the table and the HTML summary.
///
/// A case fails only when the bench did not run to its end (no result, or an error in it): the
/// targets are measured, not gated, until the list meets them (rule 5 of docs/infinite-lists.md;
/// each target's pass or fail is in the result). While a phase is measured this test does not query
/// the app: it waits on the rig's Darwin notifications (`dev.cmux.mobile.volatility.<phase>`).
class WorkspacesVolatilityUITests: XCTestCase {
    /// A list variant's launch environment and its case suffix (`WorkspacesVolatilityLiveStructureUITests`).
    class var variant: (suffix: String, environment: [String: String]) { ("", [:]) }
    /// The look a variant runs in: dark, and a text size (`UIContentSizeCategory` raw value; nil: the default).
    class var look: (dark: Bool, textSize: String?) { (false, nil) }

    /// Strict: every target the result measures must pass (`CMUX_MOBILE_VOLATILITY_GATE=1` in the
    /// runner's environment, `TEST_RUNNER_CMUX_MOBILE_VOLATILITY_GATE=1` from xcodebuild; the CI
    /// job `cmux-next-ios-volatility.yml` sets it).
    static var gates: Bool { ProcessInfo.processInfo.environment["CMUX_MOBILE_VOLATILITY_GATE"] == "1" }

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testSteady545() { bench("steady", rows: 545) }
    @MainActor func testHeavy545() { bench("heavy", rows: 545) }
    @MainActor func testBurst545() { bench("burst", rows: 545) }
    @MainActor func testSteady5000() { bench("steady", rows: 5000) }
    @MainActor func testHeavy5000() { bench("heavy", rows: 5000) }
    @MainActor func testBurst5000() { bench("burst", rows: 5000) }
    /// The realism run: the stress-mock fleet's 500 Codex chats (`StressMockFleet`, no model), at 8
    /// turn changes a second.
    @MainActor func testStressMock500() {
        bench("stress-mock", rows: 500, extra: ["CMUX_MOBILE_STRESS_MOCK": "500", "CMUX_MOBILE_STRESS_MOCK_RATE": "8"])
    }
    /// A short list (a screen and a half: the list's end and its top both on screen in flings).
    @MainActor func testBurst40() { bench("burst", rows: 40) }
    /// The heaviest list: 10,000 workspaces at 200 changes a second.
    @MainActor func testBurst10000() { bench("burst", rows: 10000) }

    @MainActor
    private func bench(_ profile: String, rows: Int, extra: [String: String] = [:]) {
        let variant = Self.variant
        let name = "\(profile)-\(rows)\(variant.suffix)"
        XCUIDevice.shared.orientation = .portrait
        let look = Self.look
        XCUIDevice.shared.appearance = look.dark ? .dark : .light
        let app = XCUIApplication()
        if let size = look.textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", size] }
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_VOLATILITY"] = profile
        app.launchEnvironment["CMUX_MOBILE_LIST_COUNT"] = "\(rows)"
        app.launchEnvironment["CMUX_MOBILE_VOLATILITY_CASE"] = name
        app.launchEnvironment["CMUX_MOBILE_VOLATILITY_FINGER"] = "1"
        // A P1b run passes its switch through (TEST_RUNNER_CMUX_MOBILE_LIST_LIVE_STRUCTURE=1).
        if let live = ProcessInfo.processInfo.environment["CMUX_MOBILE_LIST_LIVE_STRUCTURE"] {
            app.launchEnvironment["CMUX_MOBILE_LIST_LIVE_STRUCTURE"] = live
        }
        for (key, value) in extra.merging(variant.environment, uniquingKeysWith: { $1 }) { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"]
        app.launch()
        defer { app.terminate() }
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 5) { app.buttons["Manaflow"].tap() }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 60), "\(name): the Workspaces list\n\(app.debugDescription)")
        let status = app.descendants(matching: .any)["list.volatility"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30), "\(name): the bench's status element\n\(app.debugDescription)")
        edgeShot(app, "VOLATILITY-\(name)-start")

        // The rig's script runs on its own (about 30 s of phases; a list that falls to a few frames a
        // second takes longer to settle between them); this test waits without touching the app.
        let ready = XCTDarwinNotificationExpectation(notificationName: "dev.cmux.mobile.volatility.finger-ready")
        RigSignal.post("volatility-start")
        let slack: TimeInterval = rows > 5000 ? 600 : rows > 1000 ? 420 : 150
        XCTAssertEqual(XCTWaiter().wait(for: [ready], timeout: slack), .completed, "\(name): the rig never reached its finger phase")

        // The finger's touches go through SpringBoard's coordinate space: XCUITest resolves a gesture's
        // element (an accessibility snapshot, and a wait for the app to idle) on that element's app, and
        // on this app that ran on its main thread before every gesture, 50 to 100 ms each, so the
        // bench measured its own driver (every case's hold and finger-fling hitched, steady-545 too,
        // 2026-12-16). The touches land on whatever is on screen there: this app's list.
        let frame = list.frame
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let origin = screen.coordinate(withNormalizedOffset: .zero)
        func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: frame.minX + frame.width * x, dy: frame.minY + frame.height * y))
        }
        _ = origin.screenPoint
        // A finger held on the list (a short drag, then 4 s still) while the Mac keeps changing.
        RigSignal.post("volatility-hold")
        let hold = at(0.5, 0.6)
        hold.press(forDuration: 0.05, thenDragTo: hold.withOffset(CGVector(dx: 0, dy: -24)), withVelocity: .slow,
                   thenHoldForDuration: 4)
        // Real flings both ways, and a slow drag back.
        RigSignal.post("volatility-fling")
        // XCTest's own count of the scroll hitches (the render server's frames, which the rig's
        // display link on the main thread cannot see), in the result bundle beside the rig's.
        let options = XCTMeasureOptions()
        options.iterationCount = 1
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            // A fast swipe: 60 % of the list's height at XCUIGestureVelocity.fast.
            for _ in 0..<3 { at(0.5, 0.8).press(forDuration: 0.01, thenDragTo: at(0.5, 0.2), withVelocity: .fast, thenHoldForDuration: 0) }
            for _ in 0..<3 { at(0.5, 0.2).press(forDuration: 0.01, thenDragTo: at(0.5, 0.8), withVelocity: .fast, thenHoldForDuration: 0) }
        }
        let start = at(0.5, 0.7)
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow,
                    thenHoldForDuration: 0.3)
        let done = XCTDarwinNotificationExpectation(notificationName: "dev.cmux.mobile.volatility.done")
        RigSignal.post("volatility-finger-done")
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: slack), .completed, "\(name): the rig wrote no result")

        let json = status.label
        edgeShot(app, "VOLATILITY-\(name)-end")
        edgeNote(json, "VOLATILITY-\(name)")
        print("VOLATILITY \(name) \(json)")
        let result = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        XCTAssertNotNil(result, "\(name): the result is not JSON: \(json.prefix(400))")
        XCTAssertNil(result?["error"], "\(name): \(result?["error"] ?? "")")
        let total = result?["total"] as? [String: Any]
        XCTAssertGreaterThan(total?["frames"] as? Int ?? 0, 300, "\(name): the bench measured too few frames")
        XCTAssertGreaterThan(total?["writes"] as? Int ?? 0, 0, "\(name): nothing was written to the list")
        guard Self.gates else { return }
        // Every measured target (pass true or false; null rows only report).
        let targets = result?["targets"] as? [[String: Any]] ?? []
        XCTAssertFalse(targets.isEmpty, "\(name): the result has no targets")
        for target in targets where (target["pass"] as? Bool) == false {
            XCTFail("\(name): \(target["metric"] ?? "?") = \(target["value"] ?? "?") (target \(target["target"] ?? "?"))")
        }
        let examples = (total?["motion"] as? [String: Any])?["examples"] as? [String] ?? []
        if !examples.isEmpty { print("VOLATILITY \(name) motion examples: \(examples.joined(separator: "; "))") }
    }
}

/// The same cases with the list as it was before live structure became the default (`-off`,
/// `CMUX_MOBILE_LIST_LIVE_STRUCTURE=0`): reorders held while the list moves, nothing animated under
/// it. The before of the 2026-12-16 change, kept to compare.
final class WorkspacesVolatilityOffUITests: WorkspacesVolatilityUITests {
    override class var variant: (suffix: String, environment: [String: String]) {
        ("-off", ["CMUX_MOBILE_LIST_LIVE_STRUCTURE": "0"])
    }
}

/// The cases in dark mode (`-dark`).
final class WorkspacesVolatilityDarkUITests: WorkspacesVolatilityUITests {
    override class var variant: (suffix: String, environment: [String: String]) { ("-dark", [:]) }
    override class var look: (dark: Bool, textSize: String?) { (true, nil) }
}

/// The cases at an accessibility text size (`-ax3`): names and status lines wrap, rows are measured per row.
final class WorkspacesVolatilityLargeTextUITests: WorkspacesVolatilityUITests {
    override class var variant: (suffix: String, environment: [String: String]) { ("-ax3", [:]) }
    override class var look: (dark: Bool, textSize: String?) { (false, "UICTContentSizeCategoryAccessibilityXXXL") }
}

/// The cases with every other group folded from the start (`-folded`): headers with no rows under
/// them among open groups, and rows moving into and out of folded groups.
final class WorkspacesVolatilityFoldedUITests: WorkspacesVolatilityUITests {
    override class var variant: (suffix: String, environment: [String: String]) { ("-folded", ["CMUX_MOBILE_VOLATILITY_FOLDED": "1"]) }
}

/// The same cases with the Workspaces list's live structure on (DEV `workspaces.liveStructure`, the
/// I40 P1b prototype: no reorder held while the list moves, every structure change animated). On a
/// build without it the switch does nothing and the cases measure today's list. Case names end in
/// `-ls`, so a base run and this one sit side by side in summarize.py.
final class WorkspacesVolatilityLiveStructureUITests: WorkspacesVolatilityUITests {
    override class var variant: (suffix: String, environment: [String: String]) {
        ("-ls", ["CMUX_MOBILE_LIST_LIVE_STRUCTURE": "1"])
    }
}
