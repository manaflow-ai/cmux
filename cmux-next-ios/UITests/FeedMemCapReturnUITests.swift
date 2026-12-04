import XCTest

/// MEM-CAP evidence (PR #73376): a Feed of 3,000 plain events (more than the window holds; the head keeps
/// the rest on disk), read deep, then back to the top by the status bar's return and by the "N new"
/// pill, with the top measured for 3 s after each landing. The app's return probe
/// (`CMUX_MOBILE_FEED_RETURN_PROBE`, `FeedReturnProbe`) drives and measures in the app: an
/// accessibility query walks every row, and at a thousand rows and more it did not finish (two
/// fleet runs hit the 3 h limit). This test launches it, keeps the recording going, and attaches its
/// `MEMCAP-` lines (the `MEMCAP` attachment). A measurement run against the merge base and the head
/// on the same host: it fails only when the probe did not finish or no way back landed.
final class FeedMemCapReturnUITests: XCTestCase {
    @MainActor
    func testReturnsToTheTopFromDeepHoldThere() {
        let nonce = UUID().uuidString
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS"] = "3000"
        // Live events while the reader is deep: the pill counts them.
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_LIVE"] = "2"
        app.launchEnvironment["CMUX_MOBILE_FEED_RETURN_PROBE"] = nonce
        // Answers and finished cards only: open asks and failures stay in memory whatever the window,
        // and with the default seed's (3 in 8 asks) the head never had to spill.
        app.launchEnvironment["CMUX_MOBILE_FEED_STRESS_PLAIN"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on", "-cmux-mobile-no-restore"]
        app.launch()

        // The probe's file is found through the simulator's data directory: without it nothing is read.
        guard ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] != nil else {
            XCTFail("SIMULATOR_SHARED_RESOURCES_DIRECTORY is not set: the probe's output cannot be read")
            return
        }
        // Past the first-run pages until the probe starts (it writes its first line as the Feed comes
        // up), and never after 2 minutes: a query on the Feed walks its rows.
        var text = ""
        let t0 = Date()
        let deadline = t0.addingTimeInterval(40 * 60)
        while Date() < deadline {
            text = Self.probeText(nonce: nonce) ?? ""
            if text.contains("MEMCAP-DONE") { break }
            if text.isEmpty, Date().timeIntervalSince(t0) < 120 { app.tapFirstRunSetupPage() }
            sleep(2)
        }
        let attachment = XCTAttachment(string: text.isEmpty ? "no probe output" : text)
        attachment.name = "MEMCAP"
        attachment.lifetime = .keepAlways
        add(attachment)
        print(text)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "end"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(text.contains("MEMCAP-DONE"), "the probe did not finish: \(text.suffix(600))")
        XCTAssertTrue(text.contains("maxSlide="), "no way back landed: \(text.suffix(600))")
    }

    /// The app's `Documents/memcap-return.txt` from this launch (its first line names the nonce), found
    /// in the booted simulator's data containers (as `InputLatencyUITests.traceFile`).
    static func probeText(nonce: String) -> String? {
        guard let root = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] else { return nil }
        let candidates = ["Containers/Data/Application", "data/Containers/Data/Application"]
            .map { URL(fileURLWithPath: root).appendingPathComponent($0) }
        guard let base = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let apps = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return nil }
        for app in apps {
            let file = app.appendingPathComponent("Documents/memcap-return.txt")
            if let text = try? String(contentsOf: file, encoding: .utf8), text.contains("nonce=\(nonce)") { return text }
        }
        return nil
    }
}
