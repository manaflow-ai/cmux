import UIKit
import XCTest

/// CMUX-49: the Workspaces page's launch states on mock data, one indicator at
/// a time. A first launch says what it loads (and never "Updating…" over the
/// placeholders), an offline one says it waits for a connection, a failed one
/// says why with Retry, and a cached list whose refresh failed keeps its rows.
final class WorkspacesLaunchStatesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ demo: String, appearance: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmux-mobile-demo", demo] + extra
        // The app's own appearance setting wins over the device's (HomeNewMessageUITests sets both).
        if let appearance { app.launchArguments += ["-cmuxMobile.settings.appearance", appearance] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    private func text(_ app: XCUIApplication, containing value: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", value)).firstMatch
    }

    @MainActor
    func testFirstLaunchSaysWhatItLoadsWithOneIndicator() {
        let app = launch("retry-first-launch")
        defer { app.terminate() }
        let loading = app.descendants(matching: .any)["workspaces.loading"]
        XCTAssertTrue(loading.waitForExistence(timeout: 30), "first-launch placeholders\n\(app.debugDescription)")
        XCTAssertTrue(text(app, containing: "Loading workspaces").waitForExistence(timeout: 5),
                      "the placeholders say what loads\n\(app.debugDescription)")
        // Over the placeholders nothing says "Updating…" (not the title, not the top toast): one indicator.
        XCTAssertFalse(text(app, containing: "Updating").waitForExistence(timeout: 3), "no stacked Updating…")
        XCTAssertFalse(app.descendants(matching: .any)["workspaces.empty.all"].exists, "no empty claim while loading")
        XCTAssertFalse(text(app, containing: "Connect a Mac").exists, "no connect-a-Mac claim while loading")
        attach(app, "first-launch")
    }

    @MainActor
    func testFirstLaunchOfflineSaysItWaits() {
        let app = launch("retry-first-launch-offline")
        defer { app.terminate() }
        XCTAssertTrue(text(app, containing: "Waiting for a connection").waitForExistence(timeout: 30),
                      "offline first launch\n\(app.debugDescription)")
        attach(app, "first-launch-offline")
    }

    @MainActor
    func testFailedFirstLaunchSaysWhyAndOffersRetry() {
        let app = launch("retry-first-launch-failed")
        defer { app.terminate() }
        XCTAssertTrue(app.descendants(matching: .any)["workspaces.retry"].waitForExistence(timeout: 30),
                      "failed first launch\n\(app.debugDescription)")
        XCTAssertTrue(text(app, containing: "This iPhone is offline").exists, "the reason\n\(app.debugDescription)")
        // Exactly one Retry: the offline pill is status only, the page offers the retry.
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Retry")).count, 1,
                       "one Retry on screen\n\(app.debugDescription)")
        attach(app, "first-launch-failed")
    }

    @MainActor
    func testFailedRefreshKeepsTheCachedRows() {
        let app = launch("retry-refresh-failed")
        defer { app.terminate() }
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row.")).firstMatch.waitForExistence(timeout: 30),
                      "cached rows stay\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["workspaces.retry"].exists, "no error page over the rows")
        XCTAssertTrue(text(app, containing: "last known").waitForExistence(timeout: 5), "says the rows are the last known")
        attach(app, "refresh-failed")
    }

    /// The first-load hand-off (#48907, #48947, T42): the team loads, then the Macs' lists load, then
    /// an offline Mac's line comes with the list's own loading rows, then the rows (DemoDriver
    /// `retry-first-launch-handoff`, 2.5 s a phase). From the first frame that draws the page's
    /// placeholder rows to the rows, every frame draws something in the rows' band.
    ///
    /// The app reads the band at its display frames as the screen showed them
    /// (`-cmux-mobile-launch-band-meter`, `LaunchBandMeter`), and the test judges that timeline. A
    /// read costs about 20 ms on a fleet simulator, so the meter reads about every other display
    /// frame (gaps of 25-50 ms; up to about 180 ms where the app's own update at a phase change holds
    /// the main thread, when it commits no new frame either). T42: a screenshot loop saw one frame
    /// in four to six, and the blank between the page's placeholder rows and the list's own (six
    /// frames, about 0.1 s: the list's rows came a run-loop turn later and faded in from
    /// transparent) failed 2 runs in 5; the meter saw it in every run on the base (4 of 4).
    @MainActor
    func testFirstLoadHandOffKeepsThePlaceholderRowsUntilTheRows() { judgeHandOff(dark: false) }

    /// The same in dark appearance: the background and the bars are other grays.
    @MainActor
    func testFirstLoadHandOffKeepsThePlaceholderRowsUntilTheRowsDark() { judgeHandOff(dark: true) }

    /// The rows' band in points: below the search field and the loading caption, above the tab bar,
    /// on every iPhone the suite runs on (16e 390 x 844 to 17 Pro Max 440 x 956); the placeholder
    /// rows fill it in every phase.
    static let handOffBand = CGRect(x: 20, y: 190, width: 360, height: 330)
    /// How often the meter must have read the band for the run to judge it: its median gap at most
    /// three 60 Hz frames, and no gap past 0.3 s (the main thread held, the meter stopped). Past
    /// either, the run is INCONCLUSIVE, never a pass. On the base the blank lasted 0.1 s and more.
    static let maxMedianFrameGap: TimeInterval = 0.05
    static let maxFrameGap: TimeInterval = 0.3
    /// The demo's phases, as the app notes them in the meter's file (DemoDriver).
    static let handOffPhases = ["team-loading", "macs-known", "mac-line", "rows"]

    /// One frame of the meter's file: `t=<s> gap=<ms> cap=<ms> bars=<n> ink=<x> bg=<luma> bar=<luma> [BLANK]`.
    struct BandFrame {
        var t: Double
        var gapMs: Double
        var bars: Int
        var ink: Double
        var background: Int
        var blank: Bool
        var line: String
    }

    /// The meter's file: its frames, the time of each demo phase, frames it could not read, and
    /// whether it ran to its end.
    struct BandTimeline {
        var frames: [BandFrame] = []
        var notes: [String: Double] = [:]
        var unread = 0
        var done = false

        init(_ text: String) {
            for line in text.split(separator: "\n").map(String.init) {
                var fields: [String: String] = [:]
                for part in line.split(separator: " ") {
                    let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                    if pair.count == 2 { fields[pair[0]] = pair[1] }
                }
                guard let t = fields["t"].flatMap(Double.init) else { continue }
                if let note = fields["note"] { notes[note] = t; continue }
                if line.contains(" done ") { done = true; continue }
                if line.hasSuffix(" unread") { unread += 1; continue }
                guard let bars = fields["bars"].flatMap(Int.init), let ink = fields["ink"].flatMap(Double.init) else { continue }
                frames.append(BandFrame(t: t, gapMs: fields["gap"].flatMap(Double.init) ?? 0, bars: bars, ink: ink,
                                        background: fields["bg"].flatMap(Int.init) ?? -1, blank: line.hasSuffix(" BLANK"), line: line))
            }
        }
    }

    /// One run's verdict. INCONCLUSIVE (the run could not judge: a skipped frame, the wrong
    /// appearance) is retried once; BLINK (a blank band) and FAILED (anything else) never are.
    enum HandOffVerdict { case pass, blink(String), inconclusive(String, gapMs: Int?), failed(String) }

    /// The verdict on a meter's timeline: from the first frame after the team began loading that
    /// draws placeholder bars, to the meter's end (the rows settled), no frame is blank.
    static func judge(_ timeline: BandTimeline, dark: Bool) -> HandOffVerdict {
        let name = dark ? "dark" : "light"
        let missing = handOffPhases.filter { timeline.notes[$0] == nil }
        guard missing.isEmpty else { return .failed("the demo's phases \(missing) are not in the meter's file (\(name))") }
        guard timeline.done else { return .failed("the meter did not run to its end (\(name))") }
        let loading = timeline.notes["team-loading"] ?? 0
        guard let start = timeline.frames.firstIndex(where: { $0.t >= loading && $0.bars >= 3 && $0.ink < 0.003 }) else {
            return .failed("the first-load placeholder rows were never drawn in the band (\(name))")
        }
        let window = Array(timeline.frames[start...])
        let rowsAt = timeline.notes["rows"] ?? .infinity
        guard window.contains(where: { $0.t > rowsAt && $0.ink >= 0.003 }) else {
            return .failed("the rows never showed in the band (\(name))")
        }
        guard timeline.unread == 0 else {
            return .inconclusive("INCONCLUSIVE (\(name)): \(timeline.unread) frames the meter could not read", gapMs: nil)
        }
        // The appearance it ran in, from the band's own background.
        let backgrounds = window.map(\.background)
        let wrong = backgrounds.filter { dark ? $0 > 60 : $0 < 200 }
        guard wrong.isEmpty else {
            return .inconclusive("INCONCLUSIVE (\(name)): \(wrong.count) frames with a background luma not \(name) (\(wrong.prefix(5)))", gapMs: nil)
        }
        let blanks = window.filter(\.blank)
        let gaps = window.dropFirst().map(\.gapMs).sorted()
        let maxGap = gaps.last ?? 0
        let medianGap = gaps.isEmpty ? 0 : gaps[gaps.count / 2]
        // A blank seen is a blink whatever the gaps: the frames read are what the screen showed.
        guard blanks.isEmpty else {
            return .blink("the placeholder rows blinked out (\(name)): \(blanks.count) blank frames of \(window.count) from the first "
                + "placeholder frame (max gap \(Int(maxGap)) ms):\n" + blanks.prefix(40).map(\.line).joined(separator: "\n"))
        }
        guard medianGap <= maxMedianFrameGap * 1000 else {
            return .inconclusive("INCONCLUSIVE (\(name)): the meter read every \(Int(medianGap)) ms (median), over "
                + "\(Int(maxMedianFrameGap * 1000)) ms", gapMs: Int(medianGap))
        }
        guard maxGap <= maxFrameGap * 1000 else {
            let late = window.dropFirst().filter { $0.gapMs > maxFrameGap * 1000 }.prefix(10).map(\.line)
            return .inconclusive("INCONCLUSIVE (\(name)): a gap of \(Int(maxGap)) ms between frames read, over "
                + "\(Int(maxFrameGap * 1000)) ms:\n" + late.joined(separator: "\n"), gapMs: Int(maxGap))
        }
        return .pass
    }

    /// Runs the hand-off once, and once more only when the first run was INCONCLUSIVE. Both runs'
    /// timelines and verdicts are attached (`attempt 1`, `attempt 2`); the verdict is the last run's,
    /// and its message says it was retried, so the retry rate shows across runs.
    @MainActor
    private func judgeHandOff(dark: Bool) {
        let name = dark ? "dark" : "light"
        let first = handOff(dark: dark, attempt: 1)
        record(first, name: name, attempt: 1)
        var verdict = first
        var retried = ""
        if case .inconclusive(_, let gap) = first {
            retried = "retried after INCONCLUSIVE (gap \(gap.map { "\($0) ms" } ?? "n/a")): "
            verdict = handOff(dark: dark, attempt: 2)
            record(verdict, name: name, attempt: 2)
        }
        switch verdict {
        case .pass: break
        case .blink(let why): XCTFail(retried + why)
        case .inconclusive(let why, _): XCTFail(retried + why)
        case .failed(let why): XCTFail(retried + why)
        }
    }

    private func record(_ verdict: HandOffVerdict, name: String, attempt: Int) {
        let text: String
        switch verdict {
        case .pass: text = "PASS"
        case .blink(let why): text = "BLINK: " + why
        case .inconclusive(let why, _): text = "INCONCLUSIVE: " + why
        case .failed(let why): text = "FAILED: " + why
        }
        let note = XCTAttachment(string: text)
        note.name = "handoff-\(name)-attempt-\(attempt)-verdict"
        note.lifetime = .keepAlways
        add(note)
    }

    @MainActor
    private func handOff(dark: Bool, attempt: Int) -> HandOffVerdict {
        let name = dark ? "dark" : "light"
        // As HomeNewMessageUITests: the device's appearance and the app's own setting
        // (-cmuxMobile.settings.appearance), which wins over the device's. handoff-red-5 set the
        // device only, and its "dark" captures were light.
        XCUIDevice.shared.appearance = dark ? .dark : .light
        defer { XCUIDevice.shared.appearance = .light }
        let band = Self.handOffBand
        let app = launch("retry-first-launch-handoff", appearance: name,
                         extra: ["-cmux-mobile-launch-band-meter", "\(Int(band.minX)),\(Int(band.minY)),\(Int(band.width)),\(Int(band.height))"])
        defer { app.terminate() }
        // One query at launch for the meter's file, then none until it ends: a query in the app
        // costs its main thread frames the meter must read.
        let probe = app.staticTexts["debug.launch-band"].firstMatch
        guard probe.waitForExistence(timeout: 30) else { return .failed("no launch band meter (\(name))\n\(app.debugDescription)") }
        let started = Date()
        guard let path = Self.field("file", in: probe.value as? String ?? "") else {
            return .failed("the meter's probe names no file (\(name)): \(probe.value as? String ?? "nil")")
        }
        let screens = XCUIScreen.main
        let firstLoad = XCTAttachment(screenshot: screens.screenshot())
        firstLoad.name = "handoff-\(name)-attempt-\(attempt)-first-load"
        firstLoad.lifetime = .keepAlways
        add(firstLoad)
        RunLoop.current.run(until: started.addingTimeInterval(12))
        var value = probe.value as? String ?? ""
        let deadline = Date().addingTimeInterval(20)
        while Self.field("done", in: value) != "1", Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            value = probe.value as? String ?? ""
        }
        attach(app, "handoff-\(name)-attempt-\(attempt)-rows")
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .failed("the meter's file is unreadable (\(name)): \(path)")
        }
        let file = XCTAttachment(string: text)
        file.name = "handoff-\(name)-attempt-\(attempt)-frames"
        file.lifetime = .keepAlways
        add(file)
        let blankPNG = (path as NSString).deletingLastPathComponent + "/launch-band-first-blank.png"
        if let image = UIImage(contentsOfFile: blankPNG) {
            let shot = XCTAttachment(image: image)
            shot.name = "handoff-\(name)-attempt-\(attempt)-first-blank-band"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let timeline = BandTimeline(text)
        let verdict = Self.judge(timeline, dark: dark)
        let summary = XCTAttachment(string: "appearance \(name), band \(band) pt, \(timeline.frames.count) frames read, "
            + "\(timeline.frames.filter(\.blank).count) blank in all (before the first placeholder frame too), unread \(timeline.unread), "
            + "phases \(Self.handOffPhases.map { "\($0)@\(timeline.notes[$0].map { String(format: "%.3f", $0) } ?? "-")" })")
        summary.name = "handoff-\(name)-attempt-\(attempt)-summary"
        summary.lifetime = .keepAlways
        add(summary)
        return verdict
    }

    /// `key=value` from a probe's value.
    static func field(_ key: String, in value: String) -> String? {
        value.split(separator: " ").first { $0.hasPrefix(key + "=") }
            .map { String($0.dropFirst(key.count + 1)).replacingOccurrences(of: "%20", with: " ") }
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
