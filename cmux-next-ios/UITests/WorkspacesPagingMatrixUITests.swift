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

    @MainActor
    private func matrix(_ path: String, rows: Int, gated: Bool) {
        let changes = ["far-reorder", "close-delivered", "close-undelivered", "bulk-create", "resizing-renames", "needs-you",
                       "group-moves", "mixed"]
        let points = ["after-page-1", "middle", "before-last"]
        let cells = changes.flatMap { change in points.map { "\(change):\($0):\(path)" } }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_PAGING_MATRIX"] = cells.joined(separator: ",")
        app.launchEnvironment["CMUX_MOBILE_LIST_COUNT"] = "\(rows)"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"]
        let done = XCTDarwinNotificationExpectation(notificationName: "dev.cmux.mobile.paging-matrix.done")
        app.launchArguments += ZeroArm.arguments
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
            XCTAssertGreaterThan(result["jumpSamples"] as? Int ?? 0, 30, "\(path) \(name): the jump probe counted no frames")
            guard gated else { continue }
            for key in ["gaps", "duplicates", "orderErrors", "stale", "mismatch", "viewportJumps", "flashes"] {
                XCTAssertEqual(result[key] as? Int, 0, "\(path) \(name): \(key) \(result["detail"] ?? "")")
            }
        }
    }
}
