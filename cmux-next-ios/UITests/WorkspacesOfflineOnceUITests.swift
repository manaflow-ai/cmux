import XCTest

/// Workspaces with every Mac offline says so once.
///
/// Aziz, 2026-12-04, on TestFlight (iPhone 16 Plus, dark): "fix this screen, the banner is duplicated
/// twice". With every Mac offline and no workspace kept, the list drew its "Your Macs are offline"
/// note as its first item ("… to open its workspaces.", right under the moon "Offline · Retry" pill,
/// which covered its moon) and the page drew its own "Your Macs are offline" empty state in the
/// middle ("… to see its workspaces."). The inbox now says where the note goes: over the rows it
/// kept, or as the page's empty state when it kept none, never both; and the note over kept rows keeps
/// the pill's band clear above its moon.
///
/// Each case launches the mock account with every Mac offline (`-cmux-mobile-mock-macs-offline`),
/// the focused Mac's "Offline · Retry" pill (`-cmux-mobile-banner-demo mac-offline`), and attaches a
/// named screenshot (`offline-once-<case>-<look>`) and its numbers (`…-measure`, also printed as an
/// `OFFLINE-ONCE` line):
/// - nothing kept (`-cmux-mobile-mock-no-workspaces`): exactly one "Your Macs are offline", none of
///   it under the pill, and the state in the middle of the page, as `ContentUnavailableView` sits;
/// - rows kept: exactly one note, over the offline Macs' open rows, its moon clear of the pill;
/// - the page's other states, for the review's frames: the list with a Mac online, an online Mac
///   with no workspaces ("No workspaces"), and the first load's placeholder rows.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=WorkspacesOfflineOnceUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class WorkspacesOfflineOnceUITests: XCTestCase {
    static let title = "Your Macs are offline"

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testNothingKeptSaysItOnceLight() { nothingKept("light") }
    @MainActor func testNothingKeptSaysItOnceDark() { nothingKept("dark") }
    @MainActor func testRowsKeptSaysItOnceLight() { rowsKept("light") }
    @MainActor func testRowsKeptSaysItOnceDark() { rowsKept("dark") }
    @MainActor func testOtherStatesLight() { otherStates("light") }
    @MainActor func testOtherStatesDark() { otherStates("dark") }

    // MARK: Cases

    @MainActor
    private func nothingKept(_ look: String) {
        let name = "offline-once-empty-\(look)"
        let app = launch(look, ["-cmux-mobile-mock-macs-offline", "YES", "-cmux-mobile-mock-no-workspaces", "YES",
                                "-cmux-mobile-banner-demo", "mac-offline"])
        defer { app.terminate() }
        guard let pill = waitForPill(app, name) else { return }
        let places = titlePlaces(app)
        let shot = app.screenshot()
        attach(shot, name)
        let window = app.windows.firstMatch.frame
        let tabBarTop = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : window.maxY
        let center = places.first.map { $0.midY } ?? 0
        note(name, "places=\(places.map { "\(f($0.minY))-\(f($0.maxY))" }) pill=\(f(pill.minY))-\(f(pill.maxY)) "
             + "window=\(f(window.height)) tabBarTop=\(f(tabBarTop)) center=\(f(center))")
        XCTAssertEqual(places.count, 1, "\(name): \"\(Self.title)\" shows \(places.count) times\n\(app.debugDescription)")
        for place in places { expectClear(of: pill, place, name) }
        // Centred on the page, as the system's ContentUnavailableView: in its middle fifth.
        if let place = places.first {
            XCTAssertEqual(place.midY, window.midY, accuracy: window.height * 0.1,
                           "\(name): the state is at \(f(place.midY)), the page's middle is \(f(window.midY))")
        }
    }

    @MainActor
    private func rowsKept(_ look: String) {
        let name = "offline-once-rows-\(look)"
        let app = launch(look, ["-cmux-mobile-mock-macs-offline", "YES", "-cmux-mobile-banner-demo", "mac-offline"])
        defer { app.terminate() }
        guard let pill = waitForPill(app, name) else { return }
        // Every Mac offline opens their folds: the Mac Studio's rows show under the note.
        let row = app.buttons.matching(identifier: "workspace.row.ws-cmux").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(name): the offline Mac's rows are open\n\(app.debugDescription)")
        let places = titlePlaces(app)
        attach(app.screenshot(), name)
        note(name, "places=\(places.map { "\(f($0.minY))-\(f($0.maxY))" }) pill=\(f(pill.minY))-\(f(pill.maxY)) "
             + "row=\(f(row.frame.minY))")
        XCTAssertEqual(places.count, 1, "\(name): \"\(Self.title)\" shows \(places.count) times\n\(app.debugDescription)")
        if let place = places.first {
            XCTAssertLessThan(place.maxY, row.frame.minY, "\(name): the note sits over the rows")
            expectClear(of: pill, place, name)
        }
    }

    /// The moon over a "Your Macs are offline" title (a 28 pt symbol, 8 to 16 pt over the title:
    /// within 48 pt of its top) is below the pill.
    @MainActor
    private func expectClear(of pill: CGRect, _ title: CGRect, _ name: String) {
        let moon = title.minY - 48
        XCTAssertLessThanOrEqual(pill.maxY, moon,
                                 "\(name): the pill (to \(f(pill.maxY))) covers the moon over the title at \(f(title.minY))")
    }

    /// The page's other states, each a frame: the list (a Mac online), an online Mac with no
    /// workspaces, and the first load's placeholder rows. None says the Macs are offline.
    @MainActor
    private func otherStates(_ look: String) {
        let cases: [(id: String, args: [String], ready: @MainActor (XCUIApplication) -> XCUIElement)] = [
            ("list", [], { $0.buttons.matching(identifier: "workspace.row.ws-cmux").firstMatch }),
            ("online-empty", ["-cmux-mobile-mock-no-workspaces", "YES"],
             { $0.staticTexts.matching(NSPredicate(format: "label == %@", "No workspaces")).firstMatch }),
            ("loading", ["-cmux-mobile-demo", "retry-first-launch"],
             { $0.descendants(matching: .any).matching(identifier: "workspaces.loading").firstMatch }),
        ]
        for c in cases {
            let name = "offline-once-\(c.id)-\(look)"
            let app = launch(look, c.args)
            let ready = c.ready(app)
            if ready.waitForExistence(timeout: 30) {
                settle(1.5)
                attach(app.screenshot(), name)
                XCTAssertTrue(titlePlaces(app).isEmpty, "\(name): says \"\(Self.title)\" with a Mac online\n\(app.debugDescription)")
            } else {
                attach(app.screenshot(), "\(name)-missing")
                XCTFail("\(name): never showed\n\(app.debugDescription)")
            }
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ look: String, _ args: [String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", look,
                                "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light"] + args
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    /// The moon "Offline · Retry" pill's frame, once it has settled under the bars.
    @MainActor
    private func waitForPill(_ app: XCUIApplication, _ name: String) -> CGRect? {
        let retry = app.buttons["connection.retry"]
        let words = app.staticTexts.matching(NSPredicate(format: "label == %@", "Offline")).firstMatch
        guard retry.waitForExistence(timeout: 30), words.waitForExistence(timeout: 5) else {
            attach(app.screenshot(), "\(name)-no-pill")
            XCTFail("\(name): no Offline · Retry pill\n\(app.debugDescription)")
            return nil
        }
        _ = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", Self.title)).firstMatch
            .waitForExistence(timeout: 15)
        // The pill's enter animation and the list's first layout.
        settle(1.5)
        // The capsule: the moon and "Offline" to Retry, 14 pt in from its ends, at least 36 pt tall.
        let text = words.frame.union(retry.frame)
        return CGRect(x: text.minX - 36, y: min(text.minY, text.midY - 18),
                      width: text.width + 50, height: max(text.height, 36))
    }

    /// Each place on screen that says "Your Macs are offline": the innermost element there (a cell
    /// or a container that combines its children says it too).
    @MainActor
    private func titlePlaces(_ app: XCUIApplication) -> [CGRect] {
        let frames = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", Self.title))
            .allElementsBoundByIndex
            .filter { $0.exists }
            .map(\.frame)
            .filter { !$0.isEmpty && $0.maxY > 0 && $0.minY < app.windows.firstMatch.frame.maxY }
        var places: [CGRect] = []
        for frame in frames where !frames.contains(where: { $0 != frame && frame.contains($0) }) {
            if !places.contains(where: { $0.integral == frame.integral }) { places.append(frame) }
        }
        return places.sorted { $0.minY < $1.minY }
    }

    private func settle(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func f(_ value: CGFloat) -> String { String(format: "%.1f", value) }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func note(_ name: String, _ line: String) {
        print("OFFLINE-ONCE \(name) \(line)")
        let attachment = XCTAttachment(string: line)
        attachment.name = "\(name)-measure"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
