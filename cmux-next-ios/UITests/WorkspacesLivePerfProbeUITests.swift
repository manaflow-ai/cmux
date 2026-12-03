import XCTest

/// PROBE (lib/pagedlist-live-updates-i7probe only, never merged): the listperf case ws-500-live8 (500
/// workspaces, the rig's live changes 8 times a second, the rig's scroll from code) run for about 20 s
/// under `test ui=... profile`, printing the PagedList's update-path counters (`PLPROBE`, the list's
/// accessibility value) every 2 s.
final class WorkspacesLivePerfProbeUITests: XCTestCase {
    @MainActor func testWs500Live8() { run(count: 500, liveHz: 8, name: "ws-500-live8") }
    /// ws-2000 with no live changes: only the window's moves.
    @MainActor func testWs2000() { run(count: 2000, liveHz: 0, name: "ws-2000") }
    /// ws-10000 as listperf runs it (one pass at 8000 pt/s, about 63 s), to compare its rates with
    /// ws-2000's (listperf: about 100 hitch ms/s against 27).
    @MainActor func testWs10000() { run(count: 10000, liveHz: 0, name: "ws-10000", passes: 1, speed: 8000, seconds: 75) }
    /// (d): each window-move edit alternates diff and reload (`CMUX_MOBILE_PL_RELOAD_AB=1`), same run.
    @MainActor func testWs2000ReloadAB() { run(count: 2000, liveHz: 0, name: "ws-2000-ab", reloadAB: true) }
    @MainActor func testWs10000ReloadAB() { run(count: 10000, liveHz: 0, name: "ws-10000-ab", passes: 1, speed: 8000, seconds: 75, reloadAB: true) }
    /// One pass down and up at listperf's default speed, the up pass waiting at the window's top.
    @MainActor func testWs2000ReadAhead() { run(count: 2000, liveHz: 0, name: "ws-2000-ra", passes: 1, seconds: 100, reloadAB: true) }
    @MainActor func testWs500Live8ReloadAB() { run(count: 500, liveHz: 8, name: "ws-500-live8-ab", reloadAB: true) }

    @MainActor private func run(count: Int, liveHz: Int, name: String, passes: Int = 6, speed: Int? = nil, seconds: TimeInterval = 22, reloadAB: Bool = false) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_SCREEN"] = "workspaces"
        app.launchEnvironment["CMUX_MOBILE_LIST_COUNT"] = "\(count)"
        if liveHz > 0 { app.launchEnvironment["CMUX_MOBILE_LIST_LIVE_HZ"] = "\(liveHz)" }
        app.launchEnvironment["CMUX_MOBILE_LIST_PASSES"] = "\(passes)"
        if let speed { app.launchEnvironment["CMUX_MOBILE_LIST_SPEED"] = "\(speed)" }
        if reloadAB { app.launchEnvironment["CMUX_MOBILE_PL_RELOAD_AB"] = "1" }
        // The up pass waits at the window's top for the rows read back (the rig's top wait).
        app.launchEnvironment["CMUX_MOBILE_LIST_TOP_WAIT"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"]
        app.launch()
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 5) { app.buttons["Manaflow"].tap() }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 40), "the Workspaces list")
        var last = ""
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, app.state == .runningForeground {
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            guard list.exists, let value = list.value as? String, value.contains("PLPROBE"), value != last else { continue }
            last = value
            print("WSPROBE \(name) \(value)")
        }
        let attachment = XCTAttachment(string: last)
        attachment.name = "\(name)-plprobe"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertFalse(last.isEmpty, "no PLPROBE line from the list")
    }
}
