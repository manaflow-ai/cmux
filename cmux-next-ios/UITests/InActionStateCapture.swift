import XCTest

/// Harness for the in-action states report (cmuxterm-hq `reports/ios-states`).
///
/// Every scene starts the DEBUG app the way a person meets it (signed in on mock data, setup done,
/// no demo, gallery or lab screen), walks there with real taps, and lets the condition happen
/// underneath the real screen: a fault from `CMUX_MOBILE_FAULTS` (see `MockFaults` in each module's
/// mock layer), a slow mock, an empty account, a dropped mock link. It then waits until the state's
/// own text or element is on screen and takes the frame, so a frame is never taken early or late.
///
/// Console marks cut the run's screen recording into one clip per scene:
/// `INACTION|BEGIN|<id>|<look>|<unix>` at launch, `INACTION|SHOT|<id>|<look>|<unix>|ok` or
/// `...|miss:<why>` at the frame. Attachments are `inaction~~<id>~~<look>` or
/// `inactionmiss~~<id>~~<look>~~<why>`.
class InActionCaptureCase: XCTestCase {
    struct Scene {
        /// The state id from the report's inventory.
        var id: String
        var args: [String] = []
        var env: [String: String] = [:]
        /// `key=mode,...` faults for the mock layer (`CMUX_MOBILE_FAULTS`).
        var faults: String = ""
        var signedIn = true
        var setupDone = true
        /// Real taps from launch to the screen; nil on success, else why not.
        var reach: @MainActor (XCUIApplication) -> String? = { _ in nil }
        /// What proves the state is on screen: a label (contains, case-insensitive) or an identifier.
        var expect: String? = nil
        var expectID: String? = nil
        /// Seconds to wait for `expect` after `reach`.
        var timeout: Double = 20
        /// Extra seconds to hold after the state appears (lets a spinner turn, a toast finish sliding in).
        var hold: Double = 0.4
        /// Called after the frame (e.g. a second frame of what follows); optional.
        var after: (@MainActor (XCUIApplication) -> Void)? = nil
    }

    enum Look: String, CaseIterable { case light, dark }

    override func setUp() { continueAfterFailure = true }

    static var looks: [Look] {
        let raw = ProcessInfo.processInfo.environment["CMUX_INACTION_LOOKS"] ?? "light,dark"
        return raw.split(separator: ",").compactMap { Look(rawValue: String($0)) }
    }

    static var only: Set<String>? {
        guard let raw = ProcessInfo.processInfo.environment["CMUX_INACTION_ONLY"], !raw.isEmpty else { return nil }
        return Set(raw.split(separator: ",").map(String.init))
    }

    @MainActor
    func run(_ scenes: [Scene]) {
        for scene in scenes where Self.only?.contains(scene.id) ?? true {
            for look in Self.looks { run(scene, look: look) }
        }
    }

    @MainActor
    private func run(_ scene: Scene, look: Look) {
        XCUIDevice.shared.appearance = look == .dark ? .dark : .light
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        if scene.signedIn { app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1" }
        if scene.signedIn && scene.setupDone { app.launchArguments += ["-cmuxMobile.setupComplete", "YES"] }
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look.rawValue]
        app.launchArguments += scene.args
        if !scene.faults.isEmpty { app.launchEnvironment["CMUX_MOBILE_FAULTS"] = scene.faults }
        for (key, value) in scene.env { app.launchEnvironment[key] = value }
        print("INACTION|BEGIN|\(scene.id)|\(look.rawValue)|\(Date().timeIntervalSince1970)")
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        pickTeamIfAsked(app)
        var miss = scene.reach(app)
        if miss == nil {
            if let text = scene.expect {
                let el = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", text, text)).firstMatch
                if !el.waitForExistence(timeout: scene.timeout) { miss = "never showed '\(text)'" }
            } else if let id = scene.expectID {
                if !app.descendants(matching: .any)[id].firstMatch.waitForExistence(timeout: scene.timeout) { miss = "never showed #\(id)" }
            }
        }
        if scene.hold > 0 { Self.pause(scene.hold) }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.lifetime = .keepAlways
        let now = Date().timeIntervalSince1970
        if let miss {
            shot.name = "inactionmiss~~\(scene.id)~~\(look.rawValue)~~\(miss)"
            print("INACTION|SHOT|\(scene.id)|\(look.rawValue)|\(now)|miss:\(miss)")
        } else {
            shot.name = "inaction~~\(scene.id)~~\(look.rawValue)"
            print("INACTION|SHOT|\(scene.id)|\(look.rawValue)|\(now)|ok")
        }
        add(shot)
        scene.after?(app)
        app.terminate()
    }

    @MainActor
    func pickTeamIfAsked(_ app: XCUIApplication) {
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 1), app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
    }

    /// Extra frame inside `after` (e.g. the state a moment later).
    @MainActor
    func extraShot(_ id: String, _ suffix: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.lifetime = .keepAlways
        shot.name = "inaction~~\(id)+\(suffix)~~\(XCUIDevice.shared.appearance == .dark ? "dark" : "light")"
        add(shot)
    }

    static func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    // The same small helpers as UIStateCaptureCase, so lanes can share reach code.
    typealias C = UIStateCaptureCase
}
