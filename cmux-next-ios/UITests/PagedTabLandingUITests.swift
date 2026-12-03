import XCTest

/// Landing on a tab of the paged strip changes nothing on screen (Aziz, 2026-12-01: "the tab content
/// shouldn't shift when i scroll to it"), and New Tab after the last tab is a page ready before it
/// is reached (Aziz, 2026-12-01: "always warm so that the user experiences no delay").
///
/// The app's strip probe (`-cmux-strip-probe`, label `tabs.strip.probe`) says, for each landing,
/// whether the page landed on was already a live page when the swipe began. A page built only at
/// the landing replaces the picture the tab slid in as, which is the shift. Each landing is also
/// measured on screen: screenshots from the release on, each compared with the settled page; the
/// last one that still differs says when the page stopped changing (`CMUX_STRIP_SETTLE`).
///
/// Mock data: `CMUX_MOBILE_MOCK_STRIP=1` (see PagedTabStripUITests).
final class PagedTabLandingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testLandingDark() throws { try run(appearance: "dark") }

    @MainActor
    func testLandingLight() throws { try run(appearance: "light") }

    @MainActor
    private func run(appearance a: String) throws {
        let app = open(appearance: a)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        shot(app, "\(a)-00-rest")
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let region = CGRect(x: 0, y: strip.frame.maxY + 8, width: app.frame.width, height: app.frame.height * 0.72 - strip.frame.maxY)

        // Each tab of the first pane in turn: agent, agent, terminal, page, terminal.
        let order = ["t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long"]
        let kinds = ["t-strip-ho": "agent", "t-strip-greeting": "agent", "t-strip-zsh": "terminal",
                     "t-strip-docs": "browser", "t-strip-long": "terminal"]
        for (step, id) in order.enumerated() {
            let released = fling(center)
            let settle = measureSettle(app, region: region, from: released)
            let kind = kinds[id] ?? "?"
            record("CMUX_STRIP_SETTLE appearance=\(a) tab=\(id) kind=\(kind) lastChangeMs=\(settle.lastChangeMs) samples=\(settle.samples)")
            shot(app, "\(a)-\(String(format: "%02d", step + 1))-landed-\(id)")
            XCTAssertEqual(activeID(app), id, "each fling pages one tab")
            let landing = lastLanding(app)
            record("CMUX_STRIP_LANDING appearance=\(a) tab=\(id) \(landing.map { "\($0)" } ?? "none")")
            XCTAssertEqual(landing?["id"] as? String, id, "the probe saw the landing on \(id)")
            XCTAssertEqual(landing?["liveBeforeSwipe"] as? Bool, true,
                           "\(id) (\(kind)) slid in as its own live page, not a picture swapped at the landing")
            // Agent and page tabs must have stopped changing by the end of the slide (about
            // 0.6 s). The mock terminals play a scripted session (ls, git log, a build), so their
            // pixels keep changing with their output, before and after the fix alike: they are
            // measured, and their landing is checked by the probe above.
            if kind != "terminal" {
                XCTAssertLessThanOrEqual(settle.lastChangeMs, 750, "\(id) (\(kind)) kept changing after the slide ended")
            }
        }

        // Past the last tab: New Tab's page, drawn before the swipe reached it.
        let released = fling(center)
        let settle = measureSettle(app, region: region, from: released)
        // Usable: one of its rows takes a tap (the page's own element is a scroll view).
        let firstRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.newTabPage.'")).firstMatch
        let found = firstRow.exists && app.frame.contains(CGPoint(x: firstRow.frame.midX, y: firstRow.frame.midY))
        let foundMs = Int(Date().timeIntervalSince(released) * 1000)
        record("CMUX_STRIP_SETTLE appearance=\(a) tab=newTab kind=newTab lastChangeMs=\(settle.lastChangeMs) samples=\(settle.samples)")
        record("CMUX_STRIP_NEWTAB appearance=\(a) pageHittable=\(found) atMs=\(foundMs) landing=\(lastLanding(app).map { "\($0)" } ?? "none")")
        shot(app, "\(a)-06-new-tab-page")
        XCTAssertTrue(found, "New Tab's page is there and usable at the landing\n\(app.debugDescription)")
        if !found {
            // Before New Tab had a page: a swipe stopped at the last tab, and the New Tab chip made
            // a tab on the Mac. Time from that tap to the new tab being the active one.
            let chip = app.buttons["tabs.strip.new"]
            let before = chipIDs(app)
            if chip.exists {
                let tapped = Date()
                if chip.isHittable { chip.tap() } else {
                    app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: chip.frame.minX + 12, dy: chip.frame.midY)).tap()
                }
                var opened: String?
                while opened == nil, Date().timeIntervalSince(tapped) < 10 {
                    opened = chipIDs(app).first { !before.contains($0) && activeID(app) == $0 }
                    if opened == nil { pause(0.05) }
                }
                record("CMUX_STRIP_NEWTAB_CHIP appearance=\(a) opened=\(opened ?? "none") ms=\(Int(Date().timeIntervalSince(tapped) * 1000)) landing=\(lastLanding(app).map { "\($0)" } ?? "none")")
                pause(1.0)
                shot(app, "\(a)-06b-new-tab-by-chip")
            }
        }
        let landing = lastLanding(app)
        XCTAssertEqual(landing?["newTab"] as? Bool, true, "the last landing was New Tab")
        XCTAssertEqual(landing?["liveBeforeSwipe"] as? Bool, true, "New Tab's page was drawn before the swipe reached it")

        // A kind picked on it opens in its place.
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.newTabPage.'"))
        record("CMUX_STRIP_NEWTAB_ROWS \(rows.allElementsBoundByIndex.map(\.identifier))")
        if found, let first = rows.allElementsBoundByIndex.first {
            let before = chipIDs(app)
            let tapped = Date()
            // By its place on screen: XCUITest calls the glass rows not hittable.
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: first.frame.midX, dy: first.frame.midY)).tap()
            var opened: String?
            while opened == nil, Date().timeIntervalSince(tapped) < 10 {
                opened = chipIDs(app).first { !before.contains($0) }
                if opened == nil { pause(0.05) }
            }
            record("CMUX_STRIP_NEWTAB_OPEN appearance=\(a) row=\(first.identifier) opened=\(opened ?? "none") ms=\(Int(Date().timeIntervalSince(tapped) * 1000))")
            pause(1.0)
            shot(app, "\(a)-07-new-tab-opened")
            if let opened { XCTAssertEqual(activeID(app), opened, "the new tab is the active one") }
        }

        // Back from the last tab: the drag the other way lands on a live page too.
        let back = fling(center, dx: 120)
        let backSettle = measureSettle(app, region: region, from: back)
        record("CMUX_STRIP_SETTLE appearance=\(a) tab=back kind=back lastChangeMs=\(backSettle.lastChangeMs) samples=\(backSettle.samples)")
        shot(app, "\(a)-08-back")
        XCTAssertEqual(lastLanding(app)?["liveBeforeSwipe"] as? Bool, true, "paging back lands on a live page")
        record("CMUX_STRIP_PROBE appearance=\(a) \(probeText(app))")
    }

    // MARK: Helpers

    @MainActor
    private func open(appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-strip-probe",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    /// A quick fling of the strip (one page); returns when the finger lifted.
    private func fling(_ center: XCUICoordinate, dx: CGFloat = -120) -> Date {
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: dx, dy: 0)),
                     withVelocity: 2000, thenHoldForDuration: 0)
        return Date()
    }

    /// Screenshots from the release for 1.4 s, each compared with the page 2 s after the release:
    /// when the page last differed from where it settled (ms after the release) and every sample.
    private func measureSettle(_ app: XCUIApplication, region: CGRect, from released: Date) -> (lastChangeMs: Int, samples: String) {
        var shots: [(ms: Int, pixels: [UInt8])] = []
        while Date().timeIntervalSince(released) < 1.4 {
            let image = XCUIScreen.main.screenshot().image
            shots.append((Int(Date().timeIntervalSince(released) * 1000), gray(image, region: region)))
        }
        let wait = 2.0 - Date().timeIntervalSince(released)
        if wait > 0 { pause(wait) }
        let final = gray(XCUIScreen.main.screenshot().image, region: region)
        var last = 0
        var samples: [String] = []
        for s in shots {
            let d = difference(s.pixels, final)
            samples.append("\(s.ms):\(String(format: "%.3f", d))")
            if d > 0.02 { last = s.ms }
        }
        return (last, samples.joined(separator: ","))
    }

    private static let grid = (w: 45, h: 90)

    /// The region at 45x90 in gray.
    private func gray(_ image: UIImage, region: CGRect) -> [UInt8] {
        guard let cg = image.cgImage else { return [] }
        let s = image.scale
        let crop = CGRect(x: region.minX * s, y: region.minY * s, width: region.width * s, height: region.height * s).integral
        guard let part = cg.cropping(to: crop) else { return [] }
        let (w, h) = Self.grid
        var data = [UInt8](repeating: 0, count: w * h)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? data : []
    }

    /// The share of cells that differ by more than 12 levels.
    private func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        let differing = zip(a, b).filter { abs(Int($0) - Int($1)) > 12 }.count
        return Double(differing) / Double(a.count)
    }

    private func probeText(_ app: XCUIApplication) -> String {
        let probe = app.descendants(matching: .any)["tabs.strip.probe"]
        return probe.exists ? probe.label : "{}"
    }

    private func lastLanding(_ app: XCUIApplication) -> [String: Any]? {
        guard let data = probeText(app).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let landings = object["landings"] as? [[String: Any]] else { return nil }
        return landings.last
    }

    private func chipIDs(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .map { $0.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") }
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    /// The measurements, kept as a text attachment too (the fleet step exports attachments, not
    /// the runner's console).
    private var lines: [String] = []

    private func record(_ line: String) {
        print(line)
        lines.append(line)
    }

    override func tearDown() {
        if !lines.isEmpty {
            let a = XCTAttachment(string: lines.joined(separator: "\n"))
            a.name = "landing-measurements"
            a.lifetime = .keepAlways
            add(a)
        }
        super.tearDown()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("CMUX_STRIP_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "landing-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
