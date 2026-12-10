import XCTest

/// The Workspaces paging matrix (cmux-next-ios/verify/paging-matrix/README.md): the list read while the
/// Mac changes under it, a batch of changes landing exactly between page k and page k+1 (after the
/// first page, in the middle, before the last), for far reorders, closes of rows read and not read yet,
/// a burst of new workspaces, renames that change a row's size, Needs You coming and going, group moves
/// and all of them at once. Each cell runs on the live-page path (the read before snapshots, the
/// control) and on the snapshot path, at 3,500 workspaces, with the reader parked mid-list.
///
/// The app's `WorkspacesPagingMatrixRig` checks the list on screen against the Mac after the read
/// (gaps, duplicates, order errors, stale rows, mismatch; every row drawn, top to bottom), the parked
/// reader's viewport jumps and the rows that flashed out and back. The result is one JSON array, kept as
/// a `PAGING-MATRIX-<path>` attachment and a `PAGING-MATRIX <path> <json>` line.
///
/// The snapshot path must be zero in every cell; the control is reported, not gated.
final class WorkspacesPagingMatrixUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testSnapshotPath3500() { matrix("snapshot", rows: 3500, gated: true) }
    @MainActor func testLivePath3500() { matrix("live", rows: 3500, gated: false) }
    /// The progressive list (rows live from the first page): the snapshot path with each page after the
    /// batch held 1.5 s, so the phone has read the batch's events before the next page comes. Besides
    /// the end state, the list between the batch and that page is checked against the Mac's list then
    /// (`mid`: closed, stale, duplicate, missing and out-of-order rows), and the rows must have been live.
    @MainActor func testProgressive3500() { matrix("snapshot", rows: 3500, gated: true, hold: 9) }
    @MainActor func testProgressive1488() { matrix("snapshot", rows: 1488, gated: true, hold: 2.5) }
    @MainActor func testProgressive600() { matrix("snapshot", rows: 600, gated: true, hold: 2.5) }

    // MARK: Recorded tours (run with `video`): one slow read each, light and dark.
    // A 1,488-row Mac, a page (100 rows) every 1.2 s. The Mac makes its change 2.5 s after the
    // named page is asked for, then holds the next page back 4 s so the list can be seen meanwhile.

    /// Before page 2 the Mac moves three rows in view to the end of its list (out of the part
    /// read), brings four rows from far down (never read) into view, renames a row in view,
    /// closes one and opens a new one. Then the reader goes to the end of the rows read (the "Loading workspaces…" row)
    /// and stays there while the pages land.
    @MainActor func testTourLeaveAndArrive() { tours("viewport-moves:after-page-1", name: "leave-and-arrive", hold: 4) }
    /// Before page 2 the Mac adds 40 rows at the top and closes 20 of them, moves 50 rows that
    /// have not come to the top and 50 rows shown to the end, and renames 50 rows that have not come.
    @MainActor func testTourStormBeforePage2() { tours("seam-moves:after-page-1", name: "storm-before-page-2", hold: 4) }
    /// Midway the Mac closes, adds, moves and renames hundreds of rows at once. The reader sits a
    /// few screens down and stays there while the storm and the pages land.
    @MainActor func testTourStormMidList() { tours("mixed:middle", name: "storm-mid-list", hold: 4, parks: true) }
    /// The first tour with the progressive read off: the list as it was read before.
    @MainActor func testTourBefore() { tours("viewport-moves:after-page-1", name: "before", hold: 4, progressive: false) }

    @MainActor
    private func tours(_ cell: String, name: String, hold: Double, parks: Bool = false, progressive: Bool = true) {
        for look in [XCUIDevice.Appearance.light, .dark] {
            let tag = "TOUR-\(name)-\(look == .dark ? "dark" : "light")"
            XCUIDevice.shared.appearance = look
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchEnvironment["CMUX_MOBILE_PAGING_MATRIX"] = "\(cell):snapshot"
            app.launchEnvironment["CMUX_MOBILE_LIST_COUNT"] = "1488"
            app.launchEnvironment["CMUX_MOBILE_PAGING_TOUR"] = "1"
            app.launchEnvironment["CMUX_MOBILE_PAGING_DELAY"] = "1.2"
            app.launchEnvironment["CMUX_MOBILE_PAGING_HOLD"] = "\(hold)"
            if !parks { app.launchEnvironment["CMUX_MOBILE_PAGING_TOUR_END"] = "1" }
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                    "-cmuxMobile.settings.appearance", look == .dark ? "dark" : "light",
                                    "-cmuxMobile.workspaces.progressive", progressive ? "YES" : "NO"]
            let done = XCTDarwinNotificationExpectation(notificationName: "dev.cmux.mobile.paging-matrix.done")
            app.launch()
            let choose = app.scrollViews["setup.teams.choose"]
            if choose.waitForExistence(timeout: 5) { app.buttons["Manaflow"].tap() }
            let list = app.collectionViews["workspaces.list"]
            XCTAssertTrue(list.waitForExistence(timeout: 60), "the Workspaces list")
            // Seconds after the first page shows.
            let first = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Task '")).firstMatch
            XCTAssertTrue(first.waitForExistence(timeout: 60), "\(tag): the first page")
            let start = Date()
            func at(_ seconds: Double, _ shot: String) {
                let left = start.addingTimeInterval(seconds).timeIntervalSinceNow
                if left > 0 { UIStateCaptureCase.pause(left) }
                edgeShot(app, "\(tag)-\(shot)")
            }
            if parks {
                // A page every 1.2 s; the storm about 3 s in, while the reader scrolls and then sits.
                at(0, "1-first-page")
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
                for _ in 0..<3 { from.press(forDuration: 0.05, thenDragTo: to) }
                at(6, "2-parked-after-storm")
                at(11, "3-parked-pages-landing")
                at(16, "4-parked-more-pages")
            } else {
                // The Mac's change about 2 s in; the app scrolls to the end of the rows read 2 s
                // later; the pages go on from about 6 s in, one every 1.2 s.
                at(0, "1-first-page")
                at(3.2, "2-after-change")
                at(6.6, "3-end-of-rows-read")
                at(9.5, "4-pages-landing-at-end")
                at(13, "5-more-pages")
            }
            XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 300), .completed, "\(tag): the rig wrote no result")
            let status = app.descendants(matching: .any)["list.paging.matrix"].firstMatch
            XCTAssertTrue(status.waitForExistence(timeout: 30), "\(tag): the result element")
            UIStateCaptureCase.pause(1.5)
            edgeShot(app, "\(tag)-7-whole-list")
            edgeNote(status.label, tag)
            let result = ((try? JSONSerialization.jsonObject(with: Data(status.label.utf8))) as? [[String: Any]])?.first
            // The list on screen at the end, against the Mac's, row by row.
            for key in ["gaps", "duplicates", "orderErrors", "stale", "mismatch"] {
                XCTAssertEqual(result?[key] as? Int, 0, "\(tag): \(key)")
            }
            app.terminate()
        }
    }

    @MainActor
    private func matrix(_ path: String, rows: Int, gated: Bool, hold: Double = 0) {
        var changes = ["far-reorder", "close-delivered", "close-undelivered", "bulk-create", "resizing-renames", "needs-you",
                       "group-moves", "mixed"]
        if hold > 0 { changes.append("seam-moves") }
        let points = ["after-page-1", "middle", "before-last"]
        let cells = changes.flatMap { change in points.map { "\(change):\($0):\(path)" } }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_PAGING_MATRIX"] = cells.joined(separator: ",")
        app.launchEnvironment["CMUX_MOBILE_LIST_COUNT"] = "\(rows)"
        if hold > 0 { app.launchEnvironment["CMUX_MOBILE_PAGING_HOLD"] = "\(hold)" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"]
        let done = XCTDarwinNotificationExpectation(notificationName: "dev.cmux.mobile.paging-matrix.done")
        app.launch()
        defer { app.terminate() }
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 5) { app.buttons["Manaflow"].tap() }
        let list = app.collectionViews["workspaces.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 60), "the Workspaces list\n\(app.debugDescription)")
        edgeShot(app, "PAGING-MATRIX-\(path)-start")
        // The rig runs every cell on its own; this test waits without touching the app.
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 2400), .completed, "\(path): the rig wrote no result")
        let status = app.descendants(matching: .any)["list.paging.matrix"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30), "\(path): the result element")
        let json = status.label
        edgeShot(app, "PAGING-MATRIX-\(path)-end")
        edgeNote(json, "PAGING-MATRIX-\(path)")
        print("PAGING-MATRIX \(path) \(json)")
        let results = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
        XCTAssertEqual(results?.count, cells.count, "\(path): a result per cell: \(json.prefix(400))")
        for result in results ?? [] {
            let name = "\(result["change"] ?? ""):\(result["point"] ?? "")"
            XCTAssertEqual(result["settled"] as? Bool, true, "\(path) \(name): the read never settled")
            // A zero jump count means something only if the probe counted frames with the reader parked.
            // (The reader parks at row 150 of 300: a list that ends shorter has no such row.)
            if (result["rows"] as? Int ?? 0) >= 300 {
                XCTAssertGreaterThan(result["jumpSamples"] as? Int ?? 0, 30, "\(path) \(name): the jump probe counted no frames")
            }
            guard gated else { continue }
            if hold > 0 {
                let mid = result["mid"] as? [String: Any]
                XCTAssertNotNil(mid, "\(path) \(name): the list was not looked at between the batch and the next page")
                XCTAssertEqual(mid?["live"] as? Bool, true, "\(path) \(name): the rows were not live while the pages were read")
                for key in ["closed", "stale", "duplicates", "missing", "orderErrors", "prefixErrors"] {
                    XCTAssertEqual(mid?[key] as? Int, 0, "\(path) \(name): mid-read \(key)")
                }
            }
            for key in ["gaps", "duplicates", "orderErrors", "stale", "mismatch", "viewportJumps", "flashes"] {
                XCTAssertEqual(result[key] as? Int, 0, "\(path) \(name): \(key) \(result["detail"] ?? "")")
            }
        }
    }
}
