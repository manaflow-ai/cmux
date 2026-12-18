import XCTest

/// The compose panel's Open Recent row opens its folders in place, and closes them again, as one
/// panel that grows and shrinks (Aziz, 2026-12-17: "when i open / collapse open recent the menu looks
/// like it's being cut in half momentarily with one half sliding up"). Recorded with `video`; while
/// the row opens and closes, the panel's options are never on screen twice.
final class WorkspaceComposeOpenRecentUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    /// How many copies of the panel's New Terminal Workspace row are on screen, sampled for `seconds`.
    @MainActor
    static func copies(_ app: XCUIApplication, for seconds: Double) -> [Int] {
        let rows = app.descendants(matching: .any).matching(identifier: "workspaces.newTerminal")
        var counts: [Int] = []
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { counts.append(rows.count) }
        return counts
    }

    @MainActor
    func testOpenRecentOpensAndClosesInOnePanel() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces"]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        Self.pause(4)
        pickTeamIfAsked(app)
        XCTAssertNil(C.tap(C.any(app, "workspaces.new"), "New Workspace compose button"))
        Self.pause(1.2)
        let row = C.any(app, "workspaces.openRecent")
        var seen: [String: [Int]] = [:]
        for round in 1 ... 2 {
            XCTAssertNil(C.tap(row, "Open Recent (open \(round))"))
            seen["open \(round)"] = Self.copies(app, for: 0.8)
            Self.pause(0.8)
            attachShot(group: "Open Recent", id: "open-\(round)", look: .light, miss: nil)
            XCTAssertNil(C.tap(row, "Open Recent (close \(round))"))
            seen["close \(round)"] = Self.copies(app, for: 0.8)
            Self.pause(0.8)
        }
        print("OPEN-RECENT-COPIES \(seen.sorted { $0.key < $1.key })")
        for (step, counts) in seen {
            XCTAssertEqual(counts.max() ?? 0, 1, "\(step): the panel's options were on screen \(counts.max() ?? 0) times at once (\(counts))")
        }
    }
}
