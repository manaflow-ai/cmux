import XCTest

/// Aziz, 2026-12-04 17:28: "after onboarding the ios app hung here." He finished first-run setup
/// (Connect your Mac said his Mac was ready, he tapped Continue), landed on Workspaces with a busy
/// Mac's hundreds of stress workspaces in their groups, tapped Settings, and the app froze with the
/// tab bar's selection lens stretched between Workspaces and Settings.
///
/// The same walk on mock data: a fresh first run whose Connect your Mac waits, then shows the Mac
/// ready (`-cmux-mobile-setup-approval demo`), Continue, notifications' Not now, then the shell with
/// 500 stress workspaces in eight groups kept busy (`CMUX_MOBILE_STRESS_MOCK`, the path a busy Mac's
/// changes take). On the shell it goes Workspaces → Settings → Home → Workspaces three times.
///
/// The app's main-queue ping log (`CMUX_MOBILE_PING_LOG`, every turn the main thread held 100 ms or
/// more) and its stall watchdog (`CMUX_MOBILE_STALL_LOG`, the main thread's stack each 2 s it does
/// not answer) measure the main thread from the moment setup ends. A case fails when any tab's
/// screen takes more than 3 s to show after its tap, or the main thread is held 1 s or more at once.
/// Each case keeps its numbers as an `ONBOARDHANG` line and attachments, and a frame of each tab.
final class OnboardingShellHangUITests: XCTestCase {
    private let pingLog = "/tmp/cmux-onboardhang-ping-\(UUID().uuidString).jsonl"
    private let stallLog = "/tmp/cmux-onboardhang-stall-\(UUID().uuidString).txt"

    override func setUp() {
        // Every case is measured and recorded, also after an assertion fails.
        continueAfterFailure = true
    }

    override func tearDown() {
        if let text = try? String(contentsOfFile: stallLog, encoding: .utf8), !text.isEmpty {
            note(text, "main-stall-stacks")
            print("CMUX_MAIN_STALL \(text.components(separatedBy: "main thread busy").count - 1) stalls")
        }
        try? FileManager.default.removeItem(atPath: stallLog)
        try? FileManager.default.removeItem(atPath: pingLog)
    }

    @MainActor func testSetupThenTabsStayResponsiveDark() { walk("dark", .stressFleet) }
    @MainActor func testSetupThenTabsStayResponsiveLight() { walk("light", .stressFleet) }
    @MainActor func testSetupThenTabsStayResponsiveLiveFloodDark() { walk("dark", .liveFlood) }
    /// A phone that used the app before keeps its last place: a workspace on a Mac this account
    /// no longer lists (an old dev Mac), so the launch restore waits for that Mac.
    @MainActor func testSetupThenTabsStayResponsiveRestoreWaitingDark() { walk("dark", .stressFleet, savedPlace: true) }

    /// The busy Mac: the phone's stress fleet (500 rows in eight groups, a change every 125 ms through
    /// `updateWorkspaces`), or the list rig's fake Mac on the real live path (`LiveFloodRig`: 545 rows,
    /// 40 working agents whose titles change twice a second, a new workspace every second, Feed
    /// notifications), which opens Workspaces itself when the shell opens.
    enum Load: String { case stressFleet, liveFlood }

    /// One main-thread hold the ping log saw: when (host seconds) and how long.
    private struct Hold { let t: Double, ms: Double }

    @MainActor
    private func walk(_ look: String, _ load: Load, savedPlace: Bool = false) {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        switch load {
        case .stressFleet:
            app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "500"
            app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "8"
        case .liveFlood:
            app.launchEnvironment["CMUX_MOBILE_LIST_SCREEN"] = "workspaces"
            app.launchEnvironment["CMUX_MOBILE_LIST_PASSES"] = "0"
            app.launchEnvironment["CMUX_MOBILE_LIST_SETTLE"] = "0"
            app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD"] = "40"
            app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_ROWS"] = "545"
            app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_TITLE_HZ"] = "2"
            app.launchEnvironment["CMUX_MOBILE_LIST_FLOOD_ADD_SECONDS"] = "1"
        }
        app.launchEnvironment["CMUX_MOBILE_PING_LOG"] = pingLog
        app.launchEnvironment["CMUX_MOBILE_PING_MS"] = "100"
        app.launchEnvironment["CMUX_MOBILE_STALL_WATCHDOG"] = "1"
        app.launchEnvironment["CMUX_MOBILE_STALL_LOG"] = stallLog
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "NO",
                                "-cmux-mobile-setup-approval", "demo",
                                "-cmuxMobile.settings.appearance", look,
                                "-devswitch.stress.mockAgents", load == .stressFleet ? "on" : "off"]
        if savedPlace {
            // The saved place as the app writes it (JSON data), read before anything this launch saves.
            let json = #"{"rootTab":"workspaces","workspaceID":"ws-old-dev-mac","macID":"mac-old-dev"}"#
            app.launchArguments += ["-cmuxMobile.lastOpenLocation", "<" + json.utf8.map { String(format: "%02x", $0) }.joined() + ">"]
        } else {
            app.launchArguments += ["-cmux-mobile-no-restore"]
        }
        app.launch()
        defer { app.terminate() }

        // Setup, as a person passes it: the intro's Skip, the space, Connect your Mac once it says
        // the Mac is ready, then notifications' Not now.
        XCTAssertTrue(app.buttons["setup.intro.continue"].waitForExistence(timeout: 30), "setup's intro\n\(app.debugDescription)")
        app.leaveIntro()
        let team = app.buttons["Manaflow"].firstMatch
        if team.waitForExistence(timeout: 10) { team.tap() }
        let cta = app.buttons["setup.pair-mac.cta"]
        XCTAssertTrue(cta.waitForExistence(timeout: 15), "Connect your Mac\n\(app.debugDescription)")
        // The ready Mac's row is one combined element ("<Mac> is ready" and its detail).
        let ready = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "is ready")).firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 15), "Connect your Mac says the Mac is ready\n\(app.debugDescription)")
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the ride settles")], timeout: 1.5)
        let name = "ONBOARDHANG-\(load.rawValue)\(savedPlace ? "-saved" : "")-\(look)"
        shot(app, "\(name)-connect-mac-ready")
        let setupEnded = Date()
        cta.tap()
        let notNow = app.buttons["setup.notifications.not-now"]
        if notNow.waitForExistence(timeout: 8) { notNow.tap() }

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 20), "setup ends on the shell\n\(app.debugDescription)")
        // The stress rows are seeded when the shell opens.
        let workspaces = tabBar.buttons["Workspaces"], settings = tabBar.buttons["Settings"], home = tabBar.buttons["Home"]
        var switches: [(String, Double)] = []
        var bounces: [String] = []
        func go(_ button: XCUIElement, _ name: String, shows: XCUIElement) {
            let start = Date()
            button.tap()
            let shown = shows.waitForExistence(timeout: 20)
            let seconds = Date().timeIntervalSince(start)
            switches.append((name, seconds))
            print("ONBOARDHANG \(load.rawValue) \(look) tap \(name): \(String(format: "%.2f", seconds)) s\(shown ? "" : " (never showed)")")
            XCTAssertTrue(shown, "\(name) never showed after its tap (\(String(format: "%.1f", seconds)) s)\n\(app.debugDescription)")
            XCTAssertLessThan(seconds, 3, "\(name) took \(String(format: "%.1f", seconds)) s to show after its tap")
            // And it stays: nothing sends the person back to another tab on its own.
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the tab stays")], timeout: 1.5)
            let stayed = shows.exists && button.isSelected
            if !stayed { bounces.append(name) }
            XCTAssertTrue(stayed, "\(name) did not stay on screen after its tap\n\(app.debugDescription)")
        }
        let list = app.collectionViews["workspaces.list"]
        let settingsBar = app.navigationBars["Settings"]
        let homeBar = app.navigationBars["Home"]
        go(workspaces, "workspaces", shows: list)
        if load == .stressFleet {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", ".* #[0-9]{3}$")).firstMatch
                .waitForExistence(timeout: 20), "the stress rows show\n\(app.debugDescription)")
        }
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the busy Mac runs")], timeout: 3)
        shot(app, "\(name)-workspaces")
        for round in 1...3 {
            go(settings, "settings-\(round)", shows: settingsBar)
            if round == 1 { shot(app, "\(name)-settings") }
            go(home, "home-\(round)", shows: homeBar)
            if round == 1 { shot(app, "\(name)-home") }
            go(workspaces, "workspaces-\(round)", shows: list)
        }
        shot(app, "\(name)-workspaces-after")

        // The main thread from Continue on.
        let holds = readHolds(after: setupEnded.timeIntervalSince1970 - 1)
        let worst = holds.map(\.ms).max() ?? 0
        let over250 = holds.filter { $0.ms >= 250 }
        let summary = "load=\(load.rawValue)\(savedPlace ? "-saved" : "") look=\(look) holds>=100ms=\(holds.count) holds>=250ms=\(over250.count) worstMs=\(Int(worst)) "
            + "heldMs=\(Int(holds.map(\.ms).reduce(0, +))) bounces=\(bounces.joined(separator: ",")) switches=" + switches.map { "\($0.0):\(String(format: "%.2f", $0.1))" }.joined(separator: ",")
        print("ONBOARDHANG \(summary)")
        note(summary + "\n" + holds.map { "\(String(format: "%.3f", $0.t)) \(Int($0.ms)) ms" }.joined(separator: "\n"), "\(name)-main-thread")
        XCTAssertLessThan(worst, 1000, "the main thread was held \(Int(worst)) ms at once after setup: \(summary)")
    }

    private func readHolds(after start: Double) -> [Hold] {
        guard let text = try? String(contentsOfFile: pingLog, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
                  let t = object["t"], let ms = object["ms"], t >= start else { return nil }
            return Hold(t: t, ms: ms)
        }
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func note(_ text: String, _ name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
