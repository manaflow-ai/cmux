import XCTest

/// The paged strip's benchmark: frame time, hitches, main-thread busy time, CPU, memory and the work
/// done per page change while the person pages through a workspace's tabs, for each tab count and
/// mix (`StripPerfProbe` in CmuxTabsKit, `CMUX_STRIP_PERF=1`; a DEBUG build). Each test opens one
/// mock workspace, then runs every gesture in its own window: the app writes one line per window to
/// `Documents/strip-perf.jsonl`, printed here as `STRIPPERF` lines and attached.
///
/// Aziz, 2026-12-04: "even with a few tabs I feel hitches sometimes when I page-scroll between tabs".
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=StripScrollPerfUITests [--arg device=iPhone,16e] --artifact artifacts/ios-sim/evidence.zip
///
/// Run it alone on its host (timing_overlaps.py), before and after a change, on the same device.
final class StripScrollPerfUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    // Tab counts, the default mix (terminals and agent chats by turns, idle).
    @MainActor func test03Mixed() throws { try bench("c3-mixed", tabs: 3) }
    @MainActor func test10Mixed() throws { try bench("c10-mixed", tabs: 10) }
    @MainActor func test40Mixed() throws { try bench("c40-mixed", tabs: 40) }
    @MainActor func test100Mixed() throws { try bench("c100-mixed", tabs: 100) }
    @MainActor func test200Mixed() throws { try bench("c200-mixed", tabs: 200) }
    // Six panes of twenty (the all-panes strip lists all 120; the pane strip lists twenty).
    @MainActor func testPanes6x20() throws { try bench("p6x20-mixed", tabs: 20, panes: 6) }

    // Mixes at ten tabs.
    @MainActor func test10TerminalsIdle() throws { try bench("c10-term-idle", tabs: 10, kinds: "t") }
    @MainActor func test10TerminalsStreaming() throws { try bench("c10-term-stream", tabs: 10, kinds: "t", terminalStream: true) }
    @MainActor func test10Browsers() throws { try bench("c10-browser", tabs: 10, kinds: "b") }
    @MainActor func test10AgentsStreaming() throws { try bench("c10-agent-stream", tabs: 10, kinds: "a", agentStream: true) }
    @MainActor func test10AllLive() throws { try bench("c10-all-live", tabs: 10, kinds: "tab", terminalStream: true, agentStream: true) }

    // Everything live at three and forty tabs.
    @MainActor func test03AllLive() throws { try bench("c3-all-live", tabs: 3, kinds: "tab", terminalStream: true, agentStream: true) }
    @MainActor func test40AllLive() throws { try bench("c40-all-live", tabs: 40, kinds: "tab", terminalStream: true, agentStream: true) }

    // MARK: One case

    @MainActor
    private func bench(_ label: String, tabs: Int, panes: Int = 1, kinds: String? = nil, terminalStream: Bool = false,
                       agentStream: Bool = false) throws {
        if let old = Self.logFile() { try? FileManager.default.removeItem(at: old) }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TABS"] = "\(tabs)"
        if panes > 1 { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "\(panes)" }
        if let kinds { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_KINDS"] = kinds }
        if terminalStream { app.launchEnvironment["CMUX_MOBILE_MOCK_TERM_STREAM"] = "20" }
        if agentStream { app.launchEnvironment["CMUX_MOBILE_MOCK_AGENT_STREAM"] = "1" }
        app.launchEnvironment["CMUX_STRIP_PERF"] = "1"
        app.launchEnvironment["CMUX_STRIP_PERF_CASE"] = label
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", "dark",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 20), "strip\n\(app.debugDescription)")
        // The workspace's first second (cards prepared, first pages laid out) is not a gesture's.
        pause(2.5)
        let y = strip.frame.midY
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let center = origin.withOffset(CGVector(dx: app.frame.midX, dy: y))
        let pages = min(4, tabs - 1)

        // Nothing touched: what the live content costs on its own.
        window("idle") { pause(2.0) }

        // A slow page drag (a reader dragging deliberately), a normal one, a fast flick, each a page.
        for (gesture, velocity) in [("slow-drag", 120.0), ("normal-drag", 400.0)] {
            rig("first")
            pause(0.8)
            window(gesture) {
                for _ in 0..<pages {
                    center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -150, dy: 0)),
                                 withVelocity: CGFloat(velocity), thenHoldForDuration: 0.05)
                    pause(0.7)
                }
            }
        }
        rig("first")
        pause(0.8)
        window("fast-flick") {
            for _ in 0..<pages {
                fling(center)
                pause(0.7)
            }
        }
        // Flicks one after another, as fast as a thumb goes.
        rig("first")
        pause(0.8)
        window("rapid-flicks") {
            for _ in 0..<min(8, tabs - 1) {
                fling(center)
                pause(0.12)
            }
            pause(0.8)
        }
        // The quick slide (the DEV default, the fisheye dock): hold, scrub across every tab, lift on the last.
        rig("first")
        pause(0.8)
        window("quick-scrub") {
            let count = CGFloat(tabs + 1)
            let cell = (app.frame.width - 32) / count
            origin.withOffset(CGVector(dx: app.frame.midX, dy: y))
                .press(forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: 16 + (count - 1.5) * cell, dy: y)),
                       withVelocity: 400, thenHoldForDuration: 0.3)
            pause(1.0)
        }
        // A new tab at the end: a flick onto New Tab, then its menu's first kind.
        rig("last")
        pause(0.8)
        window("new-tab-end") {
            fling(center)
            pause(0.8)
            let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.newTabMenu.'")).firstMatch
            if first.waitForExistence(timeout: 2) { first.tap() }
            pause(1.5)
        }
        // A tab closed in the middle of the strip.
        rig("middle")
        pause(0.8)
        window("close-mid") {
            rig("close")
            pause(1.5)
        }
        // Pages turned while the Mac adds and closes a tab every 0.4 s.
        rig("first")
        pause(0.8)
        rig("live-on")
        window("live-update") {
            for _ in 0..<pages {
                center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -150, dy: 0)),
                             withVelocity: 400, thenHoldForDuration: 0.05)
                pause(0.7)
            }
        }
        rig("live-off")
        pause(0.5)

        guard let file = Self.logFile(), let text = try? String(contentsOf: file, encoding: .utf8) else {
            return XCTFail("the app's Documents/strip-perf.jsonl (CMUX_STRIP_PERF=1, a DEBUG build)")
        }
        for line in text.split(separator: "\n") { print("STRIPPERF \(line)") }
        let attachment = XCTAttachment(string: text)
        attachment.name = "strip-perf-\(label).jsonl"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThanOrEqual(text.split(separator: "\n").count, 9, "one line per gesture\n\(text)")
    }

    // MARK: Helpers

    /// A quick flick left: one page on.
    private func fling(_ center: XCUICoordinate) {
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)), withVelocity: 2000, thenHoldForDuration: 0)
    }

    /// Measures `body` as gesture `name` (the app's probe opens and closes the window).
    private func window(_ name: String, _ body: () -> Void) {
        post("dev.cmux.mobile.stripperf.begin.\(name)")
        pause(0.05)
        body()
        post("dev.cmux.mobile.stripperf.end")
        pause(0.3)
    }

    /// Asks the app's rig to change the workspace (`StripPerfRig`).
    private func rig(_ action: String) { post("dev.cmux.mobile.stripperf.do.\(action)") }

    private func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// The app's `Documents/strip-perf.jsonl`, found in the booted simulator's data containers.
    static func logFile() -> URL? {
        guard let root = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] else { return nil }
        let candidates = ["Containers/Data/Application", "data/Containers/Data/Application"]
            .map { URL(fileURLWithPath: root).appendingPathComponent($0) }
        guard let base = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let apps = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return nil }
        let files = apps.map { $0.appendingPathComponent("Documents/strip-perf.jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return files.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
    }
}
